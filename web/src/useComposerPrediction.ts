import { useLayoutEffect, useRef, useState, type KeyboardEvent, type RefObject } from "react";
import { client, failure } from "./client";
import type { CancelReason, Message, Prediction, PredictionEvent, Preferences } from "./types";

type Attempt = {
  nonce: string;
  answer: Message;
  id?: string;
  text?: string;
  displayUntil?: number;
  timer?: number;
  checking?: boolean;
  feedback?: Promise<boolean>;
};

// An attempt belongs to this editor instance. Only a new send receipt can arm
// it. Neither an empty draft nor re-reading an existing answer re-arms it.
export function useComposerPrediction(
  field: RefObject<HTMLTextAreaElement | null>,
  signal: AbortSignal,
  preferences: Preferences | undefined,
  available: boolean,
  latest: Message | undefined,
  draft: string,
  edit: (s: string) => void,
  atEnd: () => boolean,
  expired: () => void,
) {
  const [text, show] = useState("");
  const current = useRef<Attempt | null>(null);
  const waiting = useRef("");
  const generation = useRef(0);
  const composing = useRef(false);
  const accepted = useRef<Attempt | null>(null);
  const guardUntil = useRef(0);
  const foreground = () => document.visibilityState === "visible" && navigator.onLine && !signal.aborted;
  const enabled = !!(preferences?.composer_prediction_enabled && preferences.composer_available);
  const stats = !!preferences?.composer_feedback_enabled;
  const facts = useRef({ available, latest, stats });
  const hint = useRef<HTMLButtonElement>(null);

  function privateFailure(error: unknown) {
    if (!signal.aborted && failure(error).status === 401) expired();
    return false;
  }

  function note(a: Attempt, event: PredictionEvent) {
    if (!a.id || !facts.current.stats || signal.aborted) return;
    // Only acknowledge transitions in order. Losing optional telemetry
    // must never delay an edit or a send.
    a.feedback = (a.feedback ?? Promise.resolve(true)).then(async (ok) => {
      if (!ok || !facts.current.stats || signal.aborted) return false;
      await client.predictionEvent(a.id!, a.nonce, signal, event);
      return true;
    }).catch(privateFailure);
  }
  function cancel(a: Attempt, reason: CancelReason) {
    if (a.id && !signal.aborted)
      void client.cancelPrediction(a.id, a.nonce, signal, reason).catch(privateFailure);
  }
  function clear(reason: CancelReason = "edit") {
    generation.current++;
    waiting.current = "";
    const a = current.current;
    if (!a) return;
    current.current = null;
    clearTimeout(a.timer);
    show("");
    if (reason === "dismissed") note(a, "dismissed");
    cancel(a, reason);
  }
  function eligible(a: Attempt) {
    const { available, latest } = facts.current;
    return a === current.current && available && foreground() && atEnd() &&
      latest?.id === a.answer.id && latest?.message_revision === a.answer.message_revision &&
      !composing.current && field.current?.value === "";
  }
  function valid(a: Attempt) {
    return eligible(a) && a.displayUntil !== undefined && performance.now() < a.displayUntil;
  }
  function matches(a: Attempt, p: Prediction) {
    return p.state === "ready" && !!p.suggestion && p.prediction_id === a.id &&
      p.answer_message_id === a.answer.id && p.answer_revision === a.answer.message_revision &&
      (p.remaining_ms ?? 0) > 0;
  }
  function failed(a: Attempt, e: unknown) {
    if (current.current === a) clear("changed");
    privateFailure(e);
  }
  async function request(a: Attempt) {
    const m = a.answer;
    let p = await client.predict(m.room_id, m.id, m.message_revision, a.nonce, signal);
    a.id = p.prediction_id;
    if (!eligible(a)) {
      if (current.current === a) clear("inactive");
      else cancel(a, "inactive"); // edit before the 202 response
      return;
    }
    if (!a.id || p.state !== "pending") return clear("changed");
    // 两秒从服务端受理起算。202 后只查原请求，按服务端剩余时间退避。
    let remaining = 2000;
    const pollUntil = performance.now() + remaining;
    let backoff = 80;
    while (p.state === "pending" && performance.now() < pollUntil) {
      const wait = Math.max(p.retry_ms ?? 0, Math.min(backoff, remaining));
      await new Promise((resolve) => window.setTimeout(resolve, wait));
      if (!eligible(a)) break;
      const start = performance.now();
      p = await client.prediction(a.id, a.nonce, signal);
      if (!eligible(a)) break;
      if (matches(a,p)) {
        a.text = p.suggestion!;
        a.displayUntil = start + p.remaining_ms!;
        if (!valid(a)) break;
        show(a.text);
        a.timer = window.setTimeout(() => {
          if (a === current.current) clear("expired");
        }, a.displayUntil - performance.now());
        return;
      }
      // 仅允许同一请求的剩余时间递减，防止异常回执反复续期。
      if (p.state !== "pending" || p.prediction_id !== a.id || p.remaining_ms === undefined ||
          !Number.isSafeInteger(p.remaining_ms) || p.remaining_ms < 0 || p.remaining_ms >= remaining) break;
      remaining = p.remaining_ms;
      backoff = Math.min(backoff * 1.5, 400);
    }
    if (a === current.current) clear("expired");
  }

  useLayoutEffect(() => {
    const inactive = () => clear("inactive");
    const offline = () => clear("offline");
    document.addEventListener("visibilitychange", inactive);
    window.addEventListener("pagehide", inactive);
    window.addEventListener("offline", offline);
    return () => {
      inactive();
      accepted.current = null;
      document.removeEventListener("visibilitychange", inactive);
      window.removeEventListener("pagehide", inactive);
      window.removeEventListener("offline", offline);
    };
  }, [signal, preferences?.composer_epoch]);

  useLayoutEffect(() => {
    facts.current = { available, latest, stats };
    // Deleting or undoing the draft ends attribution, even if a later send
    // happens to use identical text.
    if (!draft || !stats || !enabled || !available) accepted.current = null;
    const a = current.current;
    if (!enabled || !available || draft !== "" || !foreground() || (a && (!eligible(a) || (a.text && !valid(a))))) {
      if (a || waiting.current) clear("changed");
      return;
    }
    if (!latest || !waiting.current || a) return;
    if (latest.sender_kind === "user" && latest.id === waiting.current) return;
    if (latest.reply_to_id !== waiting.current) {
      if (latest.sender_kind === "user") clear("changed");
      return;
    }
    if (latest.state === "streaming") return;
    waiting.current = "";
    if (!atEnd() || composing.current || latest.sender_kind !== "bot" || latest.state !== "published" || !latest.body) return;
    const attempt: Attempt = { nonce: crypto.randomUUID(), answer: latest };
    current.current = attempt;
    void request(attempt).catch((e) => failed(attempt,e));
  });

  useLayoutEffect(() => {
    const a = current.current;
    const button = hint.current;
    if (!text || !button || !a) return;
    const frame = requestAnimationFrame(() => {
      if (current.current !== a) return;
      const rect = button.getBoundingClientRect();
      const style = getComputedStyle(button);
      if (!valid(a) || !rect.width || rect.bottom > innerHeight || rect.top < 0 ||
          (parseFloat(style.fontSize) <= 17 && button.scrollHeight > Math.max(50, parseFloat(style.lineHeight) * 2 + 14)))
        return clear("changed");
      note(a,"shown");
    });
    return () => cancelAnimationFrame(frame);
  }, [text]);

  function accept() {
    const a = current.current;
    const node = field.current;
    if (!a || !node || !a.id || !a.text || a.checking || !valid(a)) return false;
    a.checking = true;
    node.focus({ preventScroll: true });
    void client.prediction(a.id, a.nonce, signal).then((result) => {
      if (a !== current.current) return;
      if (!valid(a) || !matches(a,result) || result.suggestion !== a.text ||
          document.activeElement !== node || node.readOnly) return clear("changed");
      current.current = null;
      clearTimeout(a.timer);
      show("");
      guardUntil.current = performance.now() + 400;
      // Keep native undo when the browser supports inserting into a textarea.
      if (!document.execCommand?.("insertText", false, a.text!) && !node.value) edit(a.text!);
      node.setSelectionRange(a.text!.length, a.text!.length);
      if (facts.current.stats) accepted.current = a;
      note(a,"accepted");
      cancel(a,"changed");
    }).catch((e) => failed(a,e));
    return true;
  }
  function dismiss() {
    clear("dismissed");
  }
  function key(e: KeyboardEvent<HTMLTextAreaElement>) {
    if (composing.current || e.nativeEvent.isComposing || e.nativeEvent.keyCode === 229) return true;
    if (!text || e.repeat || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return false;
    if (e.key === "Escape") {
      dismiss();
      e.preventDefault();
      return true;
    }
    if (e.key !== "Tab" || !accept()) return false;
    e.preventDefault();
    return true;
  }
  function sending(body: string) {
    const epoch = generation.current;
    const origin = accepted.current;
    return (id: string) => {
      if (origin && accepted.current === origin)
        note(origin, origin.text === body ? "sent_unchanged" : "sent_edited");
      accepted.current = null;
      if (enabled && epoch === generation.current && foreground() && facts.current.available)
        waiting.current = id;
    };
  }
  return {
    text, hint, accept, dismiss, key, sending,
    scroll() {
      if ((current.current || waiting.current) && !atEnd()) clear("inactive");
    },
    guardClick: () => performance.now() < guardUntil.current,
    changed: () => clear(),
    composition(active: boolean) {
      composing.current = active;
      if (active) clear();
    },
  };
}
