import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import type { KeyboardEvent, RefObject } from "react";
import { Avatar } from "./Avatar";
import type { GroupInfo } from "./GroupChat";

type Member = GroupInfo["members"][number];
type Query = { start: number; end: number; term: string };

// 只识别光标前的提及，跳过邮箱和英文单词中的 @。
function queryAt(el: HTMLTextAreaElement): Query | undefined {
  const end = el.selectionStart;
  if (end !== el.selectionEnd) return;
  const match = /(?<![a-zA-Z0-9_.%+@-])[@＠]([^@＠\s，。！？、,!?]{0,64})$/u.exec(el.value.slice(0, end));
  if (match) return { start: match.index, end, term: match[1].toLowerCase() };
}

// ID 随选择绑定，删除名字就不再提交。手动完整输入时只匹配本群唯一成员。
export function useGroupMentions(
  group: GroupInfo | undefined, field: RefObject<HTMLTextAreaElement | null>,
  draft: string, edit: (s: string) => void, enabled: boolean,
) {
  const list = useId();
  const [query, setQuery] = useState<Query>();
  const [index, highlight] = useState(0);
  const picked = useRef(new Map<string, string>());
  const composing = useRef(false);
  const caret = useRef<number | null>(null);
  const options = group && query && enabled
    ? group.members.filter(m => m.name.toLowerCase().includes(query.term)) : [];
  const current = options[index] ?? options[0];
  useEffect(() => {
    if (!enabled) setQuery(undefined);
    if (!draft) picked.current.clear();
  }, [draft, enabled]);
  useLayoutEffect(() => {
    if (caret.current === null) return;
    field.current?.setSelectionRange(caret.current, caret.current);
    caret.current = null;
  }, [draft, query]);
  useLayoutEffect(() => {
    if (current) document.getElementById(list + current.id)?.scrollIntoView({block:"nearest"});
  }, [list, current]);

  function sync(el: HTMLTextAreaElement) {
    if (!enabled || composing.current) return;
    setQuery(queryAt(el));
    highlight(0);
  }
  function choose(m: Member) {
    const el = field.current;
    if (!el || !query || !enabled) return;
    const prefix = draft.slice(0, query.start) + "@" + m.name + " ";
    picked.current.set(m.name, m.id);
    caret.current = prefix.length;
    edit(prefix + draft.slice(query.end).replace(/^ /, ""));
    setQuery(undefined);
    el.focus({preventScroll:true});
  }
  function key(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (!enabled || composing.current || event.nativeEvent.isComposing || event.nativeEvent.keyCode === 229) return false;
    // 切回群聊或重连的瞬间，候选还未渲染也不能把半个名字当成消息发出。
    if (!current) {
      const next = event.key === "Enter" && !event.shiftKey && queryAt(event.currentTarget);
      if (!next || !group?.members.some(m => m.name.toLowerCase().includes(next.term))) return false;
      sync(event.currentTarget);
      event.preventDefault();
      return true;
    }
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      highlight((index + (event.key === "ArrowDown" ? 1 : -1) + options.length) % options.length);
    } else if (event.key === "Escape") setQuery(undefined);
    else if ((event.key === "Enter" || event.key === "Tab") && !event.shiftKey) {
      if (!event.repeat) choose(current);
    } else return false;
    event.preventDefault();
    event.stopPropagation();
    return true;
  }
  function ids() {
    if (!group) return undefined;
    const members = [...group.members].sort((a,b) => b.name.length - a.name.length);
    const result = new Set<string>();
    for (const match of draft.matchAll(/(?<![a-zA-Z0-9_.%+@-])[@＠]/gu)) {
      const text = draft.slice(match.index + 1);
      const member = members.find(m => text.startsWith(m.name) &&
        /^(?:$|[\s，。！？、,.!?：:])/u.test(text.slice(m.name.length)));
      if (!member) continue;
      const selected = picked.current.get(member.name);
      const candidates = members.filter(m => m.name === member.name);
      const id = selected ?? (candidates.length === 1 ? member.id : undefined);
      if (id && candidates.some(m => m.id === id)) result.add(id);
    }
    return [...result];
  }
  return {
    ids, sync, key,
    composition(active: boolean, el: HTMLTextAreaElement) {
      composing.current = active;
      if (active) setQuery(undefined);
      else sync(el);
    },
    props: group ? {
      "aria-autocomplete": "list" as const,
      "aria-controls": current ? list : undefined,
      "aria-activedescendant": current ? list + current.id : undefined,
      onBlur: () => setQuery(undefined),
      onClick: (e: React.MouseEvent<HTMLTextAreaElement>) => sync(e.currentTarget),
      onKeyUp: (e: KeyboardEvent<HTMLTextAreaElement>) => {
        if (["ArrowLeft", "ArrowRight", "End", "Home"].includes(e.key)) sync(e.currentTarget);
      },
    } : {},
    menu: current && <div id={list} role="listbox" aria-label="提及群成员" className="mention-list">
      {options.map(m => <button key={m.id} type="button" role="option" id={list + m.id}
        aria-label={m.name} aria-selected={current.id === m.id} tabIndex={-1}
        onPointerDown={e => e.preventDefault()} onClick={() => choose(m)}>
        {m.look && <Avatar identity={m.id} {...m.look} size={30}/>}
        <bdi>{m.name}</bdi>
        {group?.members.some(n => n.id !== m.id && n.name === m.name) && <small>{m.id.slice(-6)}</small>}
      </button>)}
    </div>,
  };
}
