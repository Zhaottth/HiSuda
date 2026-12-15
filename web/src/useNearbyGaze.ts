import { useLayoutEffect } from "react";

// One observer and pointer loop for the entire workspace, including modal palettes.
export function useNearbyGaze(room: string | undefined, modal: boolean, reduced: boolean) {
  useLayoutEffect(() => {
    const motion = matchMedia("(prefers-reduced-motion: reduce)");
    const visible = new Set<HTMLElement>();
    let target: HTMLElement | undefined;
    let frame = 0,
      x = 0,
      y = 0;

    function reset() {
      cancelAnimationFrame(frame);
      frame = 0;
      if (!target) return;
      target.removeAttribute("data-looking");
      target.style.removeProperty("--look-x");
      target.style.removeProperty("--look-y");
      target = undefined;
    }

    function exposed(el: HTMLElement) {
      const r = el.getBoundingClientRect();
      const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
      return hit && el.contains(hit) ? r : null;
    }

    function look() {
      frame = 0;
      let nearest: HTMLElement | undefined;
      let best = Infinity,
        horizontal = 0,
        vertical = 0;
      for (const el of visible) {
        const r = el.getBoundingClientRect();
        const dx = x - r.left - r.width / 2,
          dy = y - r.top - r.height / 2;
        const distance = Math.hypot(dx, dy);
        const radius = r.width * 1.65;
        // Keep the current face through small movements across the midpoint.
        const score = distance - (el === target ? 5 : 0);
        if (distance >= radius || score >= best || !exposed(el)) continue;
        best = score;
        nearest = el;
        const gain =
          Math.min(1, (radius - distance) / (radius * 0.45)) / Math.max(distance, r.width * 0.48);
        horizontal = dx * gain;
        vertical = dy * gain;
      }
      if (target !== nearest) reset();
      if (!nearest) return;
      target = nearest;
      target.dataset.looking = "true";
      target.style.setProperty("--look-x", horizontal.toFixed(3));
      target.style.setProperty("--look-y", vertical.toFixed(3));
    }

    function move(event: PointerEvent) {
      if (
        event.pointerType !== "mouse" ||
        event.buttons ||
        motion.matches ||
        reduced ||
        document.hidden
      )
        return reset();
      x = event.clientX;
      y = event.clientY;
      if (!frame) frame = requestAnimationFrame(look);
    }

    const visibility = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        const el = entry.target as HTMLElement;
        if (entry.isIntersecting && el.isConnected) visible.add(el);
        else visible.delete(el);
        el.toggleAttribute("data-paused", !visible.has(el));
        if (target === el && (!visible.has(el) || !exposed(el))) reset();
      }
    });
    function register(node: Node, mounted: boolean) {
      if (!(node instanceof Element)) return;
      const avatars = node.matches(".avatar") ? [node] : node.querySelectorAll(".avatar");
      for (const el of avatars) {
        if (el.getAttribute("data-motion") === "still") continue;
        if (mounted) visibility.observe(el);
        else {
          visibility.unobserve(el);
          visible.delete(el as HTMLElement);
          if (target === el) reset();
        }
      }
    }
    register(document.body, true);
    const changes = new MutationObserver((records) => {
      for (const record of records) {
        record.removedNodes.forEach((node) => register(node, false));
        record.addedNodes.forEach((node) => register(node, true));
      }
      if (target && !exposed(target)) reset();
    });
    changes.observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ["open", "hidden", "class"],
    });
    const controller = new AbortController();
    const { signal } = controller;
    function leave(e: PointerEvent) {
      if (!e.relatedTarget) reset();
    }
    window.addEventListener("pointermove", move, { passive: true, signal });
    window.addEventListener("pointerout", leave, { signal });
    for (const name of [
      "pointercancel",
      "pointerdown",
      "blur",
      "resize",
      "scroll",
      "visibilitychange",
    ])
      window.addEventListener(name, reset, { capture: true, passive: true, signal });
    motion.addEventListener("change", reset, { signal });
    return () => {
      reset();
      controller.abort();
      changes.disconnect();
      visibility.disconnect();
    };
  }, [room, modal, reduced]);
}
