import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { Check, ChevronDown, Circle, CircleDot, CircleAlert, CircleMinus, CircleX, ListChecks } from "lucide-react";
import { client, failure, RequestError } from "../client";
import { finished, refreshInbox, subscribeTask } from "../events";
import type { Approval, TaskProgress, TaskStep } from "../types";
import "./TaskBox.css";

const status = {
  completed: ["已完成", Check], in_progress: ["正在做", CircleDot],
  pending: ["待做", Circle], skipped: ["已跳过", CircleMinus],
  blocked: ["等待处理", CircleAlert], failed: ["失败", CircleX], cancelled: ["已取消", CircleMinus],
} as const;
const verification = {observed: "已核对结果", user_confirmed: "用户确认", agent_report: "Agent 报告完成"};
const phase: Record<string, string> = {
  queued: "等待中", running: "正在做", waiting: "等待中", succeeded: "已完成",
  cancelled: "已停止", failed: "失败", timed_out: "已超时",
};
const clock = new Intl.DateTimeFormat("zh-CN", {dateStyle: "short", timeStyle: "medium"});
const stamp = (value: string) => clock.format(new Date(value));

function waiting(task: TaskProgress) {
  if (task.paused) return "已暂停";
  if (finished(task)) return phase[task.task_state];
  if (task.waiting_reason === "approval") return "等待你批准";
  if (task.waiting_reason === "external_result") return "等待结果";
  if (task.waiting_reason === "verification_required") return "等待核实结果";
  if (task.waiting_reason === "step_limit") return "已达步数上限";
  if (task.waiting_reason === "cost_limit") return "已达费用上限";
  if (task.waiting_reason === "repeated_tool_error") return "操作连续失败";
  if (task.waiting_reason) return "等待处理";
  return "";
}

function Step({step, wait}: {step: TaskStep; wait: string}) {
  const [label, Icon] = status[step.status];
  const active = step.status === "in_progress" || step.status === "blocked";
  const checked = step.verification_level && verification[step.verification_level];
  return <li data-status={step.status}>
    <details>
      <summary>
        <Icon size={15} aria-hidden />
        <span>{step.title}</span>
        <small>{checked || (active && wait) || label}</small>
      </summary>
      <div>更新于 {stamp(step.updated_at)}</div>
      {step.evidence_refs.includes("source") && <div>依据为上方的原始消息</div>}
      {step.evidence_refs.some(ref => ref.startsWith("verified:")) && <div>已核对本次操作的成功回执</div>}
      {step.child_progress?.map(item => <div key={item.progress_ref}>
        {phase[item.execution_phase] || "等待更新"}
        {item.total_units != null && item.completed_units != null &&
          " · " + item.completed_units + " / " + item.total_units + (item.unit || "")}
        {" · "}{stamp(item.updated_at)}
      </div>)}
    </details>
  </li>;
}

export function TaskBox({id, source, signal, expired, stream, recipient}: {
  id: string; source: string; signal: AbortSignal; expired: () => void; stream: boolean; recipient: boolean;
}) {
  const [task, show] = useState<TaskProgress>();
  const [expanded, expand] = useState(true);
  const [detail, describe] = useState(false);
  const [approval, review] = useState<Approval>();
  const [action, ask] = useState<"pause" | "cancel">();
  const [notice, notify] = useState("");
  const [error, warn] = useState("");
  const [busy, lock] = useState(false);
  const list = useRef<HTMLOListElement>(null);
  const ended = useRef(expired);
  ended.current = expired;

  function accept(next: TaskProgress) {
    if (next.task_id !== id || next.source_id !== source) throw new RequestError(410);
    show(old => old && (old.visible_seq > next.visible_seq || old.task_revision > next.task_revision ||
      old.plan_revision > next.plan_revision) ? old : next);
  }
  useEffect(() => {
    const stop = subscribeTask(id, source, stream, state => {
      if (signal.aborted) return;
      if (state.snapshot) accept(state.snapshot);
      else { show(undefined); review(undefined); ask(undefined); }
      notify(state.connection === "reconnecting" ? "正在重新连接" : state.error || "");
    }, () => ended.current());
    signal.addEventListener("abort", stop);
    return () => {signal.removeEventListener("abort", stop); stop();};
  }, [id, source, signal, stream]);

  useEffect(() => {
    if (recipient && stream && task?.task_state === "succeeded") refreshInbox();
  }, [recipient, stream, task?.task_state]);

  const current = task?.steps.find(s => s.status === "in_progress" || s.status === "blocked");
  useLayoutEffect(() => {
    const ol = list.current;
    const item = ol?.querySelector<HTMLElement>('[data-status="in_progress"], [data-status="blocked"]');
    if (ol && item && (item.offsetTop < ol.scrollTop ||
      item.offsetTop + item.offsetHeight > ol.scrollTop + ol.clientHeight))
      ol.scrollTop = item.offsetTop - item.offsetHeight;
  }, [expanded, current?.step_id, task?.plan_revision]);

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
      if (f.status === 403 || f.status === 404) { show(undefined); review(undefined); }
      warn(f.status === 409 ? "任务已变化，请重新查看进度。" : f.message);
    } finally {
      lock(false);
    }
  }

  if (!task) return notice || error ? <small role="status">{notice || error}</small> : null;
  const wait = waiting(task);
  const closed = finished(task);
  const parts = task.part_states;
  const parallel = parts && parts.length > 1;
  // 单步交付无需清单，仍保留异常提示及有待用户处理的审批、暂停入口。
  if (task.total_steps <= 1 && !parallel && !task.approval_id && !task.paused && !action) {
    const issue = task.output_truncated ? "回复达到长度上限，未交付完整内容。没有自动重试。"
      : task.waiting_reason === "verification_required" ? "结果仍待核实，请勿重复发送。"
      : closed && task.task_state !== "succeeded" ? wait : error || notice;
    return issue ? <small className="task-issue" role="status">{issue}</small> : null;
  }
  const total = parallel ? parts.length : task.total_steps;
  const completed = parallel ? parts.filter(state => state === "succeeded").length : task.completed_steps;
  const pending = approval && task.approval_id === approval.id && !task.paused && !closed;
  const progress = async () => {
    try {
      accept(await client.progress(id, signal, task.progress_cursor));
    } catch (e) {
      if (failure(e).status !== 410) throw e;
      accept(await client.progress(id, signal));
    }
  };
  const control = (op: "pause" | "resume" | "cancel") => run(async () => {
    await client.control(task, op, signal);
    ask(undefined);
    review(undefined);
    await progress();
  });
  const decide = (answer: "approve" | "deny") => run(async () => {
    if (!pending) return;
    await client.decide(approval, answer, signal);
    review(undefined);
    await progress();
  });

  return <section className="task-box" aria-label="任务清单">
    <button className="task-header" aria-expanded={expanded} aria-controls={"plan-" + id}
      onClick={() => expand(!expanded)}>
      <ListChecks size={17} aria-hidden /><strong>{parallel ? "并行分工" : "任务"}</strong>
      <span aria-live="polite">已完成 {completed} / {total}</span>
      <ChevronDown size={15} aria-hidden />
    </button>
    {!expanded && current && !closed && <div className="task-current">{current.title}</div>}
    <div id={"plan-" + id} hidden={!expanded}>
      {task.adjusted && <small>任务清单已调整</small>}
      <ol ref={list}>{parallel ? parts.map((state, index) => (
        <li key={index} className="part-state">
          {state === "succeeded" ? <Check size={15} aria-hidden /> : <Circle size={15} aria-hidden />}
          第 {index + 1} 份<small>{state === "ready" ? "排队中" : phase[state] || "等待更新"}</small>
        </li>
      )) : task.steps.map(step => <Step key={step.step_id} step={step} wait={wait} />)}</ol>
      {wait && (!current || closed) && <small role="status">{wait}</small>}
      {detail && <div className="task-note" role="status">
        <div>任务更新于 {stamp(task.task_updated_at)}</div>
        <div>清单更新于 {stamp(task.plan_updated_at)}</div>
        {task.actual_cost_micro != null && <div>实际费用（开发计量）{task.actual_cost_micro} 微单位</div>}
      </div>}
      {closed && task.task_state === "cancelled" &&
        <div className="task-note">任务已停止推进，已发出的操作仍可能返回结果。</div>}
      <fieldset disabled={busy}>
        <button onClick={() => detail ? describe(false) : run(async () => {await progress(); describe(true);})}>
          {detail ? "收起进度" : "查看进度"}</button>
        {!closed && <>
          {task.paused ? <button onClick={() => control("resume")}>继续任务</button> :
            <button onClick={() => {review(undefined); ask("pause");}}>暂停</button>}
          <button onClick={() => {review(undefined); ask("cancel");}}>停止</button>
          {task.approval_id && !task.paused && !pending && <button className="task-primary" onClick={() => run(async () => {
            const a = await client.approval(task.approval_id!, signal);
            if (a.id !== task.approval_id || a.target.task !== id || a.tool !== "multiply_integers" ||
              a.tool_version !== "1" || a.state !== "pending" || a.amount_micro !== 0)
              throw new RequestError(409);
            ask(undefined);
            review(a);
          })}>查看审批</button>}
          {action && <div className="task-note">
            <div>{action === "pause" ? "暂停" : "停止"}该任务及其子任务？已发出的操作仍可能返回结果。</div>
            <button onClick={() => ask(undefined)}>返回</button>
            <button className="task-primary" onClick={() => control(action)}>
              {action === "pause" ? "确认暂停" : "确认停止"}</button>
          </div>}
          {pending && <div className="task-note">
            <div>仅为本任务计算 {approval.arguments.a} × {approval.arguments.b} 一次，计算工具免费。</div>
            <div>有效期至 {stamp(approval.expires_at)}</div>
            <button onClick={() => review(undefined)}>返回</button>
            <button onClick={() => decide("deny")}>拒绝</button>
            <button className="task-primary" onClick={() => decide("approve")}>批准一次</button>
          </div>}
        </>}
      </fieldset>
      {(notice || error) && <small role="alert">{notice || error}</small>}
    </div>
  </section>;
}
