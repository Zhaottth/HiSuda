import { useLayoutEffect, useEffect, useId, useRef, useState, type CSSProperties } from "react";
import "./avatar-motion.css";
export const botColors = {
  石墨黑: "#000000",
  可可棕: "#a06b39",
  莓果红: "#fb2b3e",
  珊瑚橙: "#fd690f",
  麦芽金: "#f59312",
  柠檬黄: "#ffd400",
  海松绿: "#14c16f",
  深湖青: "#13b7a2",
  晴空蓝: "#1e86fc",
  鸢尾紫: "#8f59f9",
  玫红: "#f93498",
  雨雾灰: "#959595",
} as const;
export type BotColor = keyof typeof botColors;
export const darkGraphite = "#ffffff";
// Stored identifiers stay stable when the visible palette changes.
export const colorNames: Record<BotColor, string> = {
  晴空蓝: "晴空蓝",
  海松绿: "绿色",
  麦芽金: "琥珀金",
  珊瑚橙: "橙色",
  鸢尾紫: "紫色",
  莓果红: "红色",
  雨雾灰: "银灰",
  深湖青: "青色",
  石墨黑: "石墨黑",
  可可棕: "棕色",
  柠檬黄: "柠檬黄",
  玫红: "玫红",
};
const characters = {
  圆角方形: {
    color: botColors.晴空蓝,
    eyeY: 24.5,
    d: "M18 6H30A12 12 0 0 1 42 18V30A12 12 0 0 1 30 42H18A12 12 0 0 1 6 30V18A12 12 0 0 1 18 6Z",
    pressed:
      "M17 9H31A12 11 0 0 1 43 20V31A12 11 0 0 1 31 42H17A12 11 0 0 1 5 31V20A12 11 0 0 1 17 9Z",
  },
  苏打饼干: {
    color: botColors.麦芽金,
    eyeY: 25,
    d: "M10 12Q13 7 18 8Q21 9 24 8Q27 7 30 8Q35 7 38 12Q42 16 41 23Q42 29 40 35Q38 41 31 41Q27 42 24 41Q20 42 17 41Q9 41 7 34Q6 29 7 24Q6 16 10 12Z",
    pressed:
      "M9 14Q12 9 18 10Q21 11 24 10Q27 9 30 10Q36 8 39 14Q43 17 42 24Q43 30 41 35Q38 41 31 41Q27 42 24 41Q20 42 17 41Q8 41 6 34Q5 29 6 24Q5 17 9 14Z",
  },
  圆形: {
    color: botColors.麦芽金,
    eyeY: 24.5,
    d: "M42 24A18 18 0 1 1 6 24A18 18 0 1 1 42 24Z",
    pressed: "M43 25A19 16.5 0 1 1 5 25A19 17 0 1 1 43 25Z",
  },
  柔方形: {
    color: botColors.鸢尾紫,
    eyeY: 24.5,
    d: "M22 6H26A16 16 0 0 1 42 22V26A16 16 0 0 1 26 42H22A16 16 0 0 1 6 26V22A16 16 0 0 1 22 6Z",
    pressed:
      "M21 9H27A16 15 0 0 1 43 24V27A16 15 0 0 1 27 42H21A16 15 0 0 1 5 27V24A16 15 0 0 1 21 9Z",
  },
  胶囊: {
    color: botColors.莓果红,
    eyeY: 24,
    d: "M17 11H31A13 13 0 0 1 31 37H17A13 13 0 0 1 17 11Z",
    pressed: "M17 13H32A13.5 12 0 0 1 32 37H16A13 12 0 0 1 17 13Z",
  },
  正六边形: {
    color: botColors.鸢尾紫,
    eyeY: 24,
    d: "M19 7H29Q34 7 37 12L41 19Q44 24 41 29L37 36Q34 41 29 41H19Q14 41 11 36L7 29Q4 24 7 19L11 12Q14 7 19 7Z",
    pressed:
      "M19 9H29Q35 8 38 14L42 21Q45 26 41 31L37 37Q34 41 29 41H19Q13 41 10 36L6 30Q3 25 7 20L10 15Q13 10 19 9Z",
  },
  圆角三角: {
    color: botColors.海松绿,
    eyeY: 24,
    d: "M15 12Q24 -2 33 12L40 25Q49 42 32 42H16Q-1 42 8 25Z",
    pressed: "M15 14Q24 1 33 14L42 28Q50 42 33 42H15Q-2 42 6 28Z",
  },
  圆角菱形: {
    color: botColors.深湖青,
    eyeY: 24,
    d: "M17 7Q24 0 31 7L41 17Q48 24 41 31L31 41Q24 48 17 41L7 31Q0 24 7 17Z",
    pressed: "M16 9Q24 3 32 9L42 19Q49 25 41 32L30 42Q24 47 16 41L6 31Q-1 25 7 18Z",
  },
  拱门: {
    color: botColors.鸢尾紫,
    eyeY: 26,
    d: "M6 25C6 14 13 5 24 5S42 14 42 25V31Q42 41 32 41H16Q6 41 6 31Z",
    pressed: "M5 27C4 16 13 8 24 7S43 16 43 26V32Q43 41 32 41H16Q5 41 5 32Z",
  },
  竖胶囊: {
    color: botColors.柠檬黄,
    eyeY: 23,
    d: "M10 18A14 14 0 0 1 38 18V30A14 14 0 0 1 10 30Z",
    pressed: "M9 20A15 13 0 0 1 39 20V30A15 13 0 0 1 9 30Z",
  },
  圆角梯形: {
    color: botColors.玫红,
    eyeY: 25,
    d: "M14 14Q16 8 23 8H25Q32 8 34 14L41 29Q46 41 33 41H15Q2 41 7 29Z",
    pressed: "M13 16Q15 10 23 10H25Q33 9 35 16L42 30Q47 41 33 41H15Q1 41 6 30Z",
  },
  扁椭圆: {
    color: botColors.珊瑚橙,
    eyeY: 24,
    d: "M45 24A21 14 0 1 1 3 24A21 14 0 1 1 45 24Z",
    pressed: "M45.5 25A21.5 12.5 0 1 1 2.5 25A21.5 13 0 1 1 45.5 25Z",
  },
} as const;
export type Shape = keyof typeof characters;
export const shapes = Object.keys(characters) as Shape[];
export const defaultShape = "圆角方形";
export function bodyColor(shape: Shape, color?: BotColor) {
  return color ? botColors[color] : characters[shape].color;
}

// 同一个搭档的侧栏、群头像和标题共用这次表情，静态照片不参与。
const expressions = new EventTarget();
export function express(id: string, emoji: string) {
  expressions.dispatchEvent(new CustomEvent(id, { detail: emoji }));
}
const moods: Record<string,string> = {
  "😂": "laugh", "👎": "sad", "😢": "sad", "😮": "surprised", "🤔": "curious",
  "❤️": "love", "🎉": "cheer", "✨": "cheer", "💡": "surprised",
};

export function Avatar({
  photo,
  shape = defaultShape,
  color,
  size = 48,
  motion = "idle",
  identity,
  greet,
  praise,
}: {
  photo?: string;
  shape?: Shape;
  color?: BotColor;
  size?: number;
  motion?: "idle" | "working" | "waiting" | "still";
  identity?: string;
  greet?: string;
  praise?: number;
}) {
  const instance = useId();
  // Stable offsets keep a group of partners from breathing and blinking in unison.
  const phase =
    Array.from(identity || instance).reduce((n, c) => (n * 31 + c.charCodeAt(0)) >>> 0, 17) % 997;
  const [feedback, respond] = useState<{ id: string; mood: string; serial: number }>();
  const mood = feedback?.id === identity ? feedback?.mood : undefined;
  useEffect(() => {
    if (!identity || photo || motion === "still") return;
    let timer: number | undefined;
    let serial = 0;
    const receive = (event: Event) => {
      clearTimeout(timer);
      respond({ id: identity, mood: moods[(event as CustomEvent<string>).detail] ?? "happy", serial: ++serial });
      timer = window.setTimeout(() => respond(undefined), 2600);
    };
    expressions.addEventListener(identity, receive);
    return () => {
      clearTimeout(timer);
      expressions.removeEventListener(identity, receive);
      respond(undefined);
    };
  }, [identity, photo, motion === "still"]);
  const taps = useRef(0);
  const [blink, setBlink] = useState(0);
  useEffect(() => {
    if (!blink) return;
    const timer = window.setTimeout(() => setBlink(0), 900);
    return () => clearTimeout(timer);
  }, [blink]);
  if (photo) {
    return (
      <img
        className="avatar photo"
        data-motion="still"
        src={photo}
        style={{ "--size": size + "px" } as CSSProperties}
        alt="静态头像"
        draggable={false}
      />
    );
  }
  const character = characters[shape];
  const fill = bodyColor(shape, color);
  const graphite = fill === botColors.石墨黑;
  return (
    <span
      className="avatar"
      data-graphite={graphite ? "" : undefined}
      data-motion={motion}
      data-praised={praise ? "" : undefined}
      data-feedback={mood}
      style={
        {
          "--size": size + "px",
          "--graphite-dark-fill": graphite ? darkGraphite : undefined,
          "--motion-delay": -phase * 3 + "ms",
          "--blink-delay": -phase * 7 + "ms",
          "--work-period": 1850 + (phase % 380) + "ms",
          "--skin-rest": 'path("' + character.d + '")',
          "--skin-pressed": 'path("' + character.pressed + '")',
        } as CSSProperties
      }
      role={greet ? "button" : "img"}
      tabIndex={greet ? 0 : undefined}
      aria-label={greet ? "打招呼" + " · " + greet : shape + " 搭档"}
      onKeyDown={
        greet
          ? (e) => {
              if (e.key === "Enter" || e.key === " ") {
                e.preventDefault();
                if (!e.repeat) setBlink(++taps.current);
              }
            }
          : undefined
      }
      onClick={() => setBlink(++taps.current)}
    >
      <svg className="avatar-attention" viewBox="0 0 48 48" aria-hidden="true">
        <g className="avatar-pose">
          <g
            key={mood ? "reaction" + feedback!.serial : praise ? "joy" + praise : "tap" + blink}
            data-expression={
              mood ?? (praise
                ? "happy"
                : blink === 0
                  ? "rest"
                  : ["blink", "wink", "smile"][(blink - 1 + (greet ? phase : 0)) % 3])
            }
            className={praise ? "mascot delighted" : blink ? "mascot react" : "mascot"}
            strokeLinecap="round"
          >
            <path className="depth" d={character.d} fill={fill} />
            <g className="front">
              <path className="avatar-skin" d={character.d} fill={fill} />
              {shape === "苏打饼干" && (
                <g fill="#1a2027" opacity=".33">
                  {[15, 24, 33].map((x) => (
                    <g key={x}>
                      <circle cx={x} cy="14.5" r="1.1" />
                      <circle cx={x} cy="35" r=".85" />
                    </g>
                  ))}
                </g>
              )}
              <g transform={`translate(24 ${character.eyeY})`}>
                <g className="avatar-face">
                  <rect x="-12.5" y="-6.5" width="25" height="13" rx="6.5" fill="#303437" />
                  {mood && <>
                    <g className="feedback-dots" fill="white">
                      {[-6,0,6].map(x => <circle key={x} cx={x} cy="0" r="1.55"/>)}
                    </g>
                    <g className="feedback-face" stroke="white" fill="none" strokeWidth="1.8">
                      {mood === "sad" ? <path d="M-8 -1l4 2m8 0 4-2M-2 3q2-2.6 4 0"/> :
                        mood === "surprised" ? <><circle cx="-5.5" r="2.5"/><circle cx="5.5" r="2.5"/></> :
                        mood === "curious" ? <path d="M-8 0h4m9-2v3"/> :
                        <><path d="M-8 0q2-4.8 4 0m8 0q2-4.8 4 0"/>
                        {mood === "laugh" && <path d="M-2 1q2 5 4 0Z" fill="white" strokeWidth=".8"/>}
                        <path stroke="#ff9c9c" d="M-8 2.5h1.5m13 0H8"/></>}
                    </g>
                  </>}
                  <g className="gaze">
                    <g className="avatar-blink">
                      <g fill="white" className="eyes">
                        <rect x="-7.5" y="-2.8" width="4" height="5.6" rx="2" ry="2.8" />
                        <rect x="3.5" y="-2.8" width="4" height="5.6" rx="2" ry="2.8" />
                      </g>
                    </g>
                    <path
                      fill="none"
                      className="happy-eyes"
                      d="M-7.5 .6q2-3.8 4 0m7 0q2-3.8 4 0"
                      stroke="white"
                      strokeWidth="1.6"
                    />
                    <path className="lids" d="M-7 .5h3m8 0h3" stroke="white" strokeWidth="1.35" />
                  </g>
                </g>
              </g>
            </g>
            {(praise || mood === "love") && (
              <path
                className="joy-heart"
                d="M35 10c-5-3-3-7 .1-5.8 2-3.1 6.4-.3 3.6 3.3L35 11Z"
                fill="#e55075"
                stroke="white"
                strokeWidth=".8"
                aria-hidden="true"
              />
            )}
          </g>
        </g>
      </svg>
    </span>
  );
}

function ink(background: string) {
  return background === botColors.柠檬黄 || background === darkGraphite ? "#161a23" : "#ffffff";
}

// Keep the avatar untouched. Only tone the brightest gradient stop down for
// white text; darker stops preserve at least the same contrast.
function chatFill(hue: string, foreground: string) {
  if (foreground !== "#ffffff") return hue;
  const rgb = [1, 3, 5].map((i) => parseInt(hue.slice(i, i + 2), 16));
  for (let amount = 100; amount >= 0; amount--) {
    const channels = rgb.map((c) => Math.round(c * amount / 100));
    const [r, g, b] = channels.map((channel) => {
      const c = channel / 255;
      return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    });
    // 4.57:1 at the brightest stop, with headroom above the 4.5:1 target.
    if (r * 0.2126 + g * 0.7152 + b * 0.0722 <= 0.18) return `rgb(${channels.join(" ")})`;
  }
  return "#000000";
}
function botHue(bot: Look, dark: boolean) {
  return dark && bot.color === "石墨黑" ? darkGraphite : bodyColor(bot.shape, bot.color);
}
export type Look = { shape: Shape; color?: BotColor; photo?: string };
export function botAccent(bot: Look, dark: boolean) {
  const hue = botHue(bot, dark);
  const foreground = ink(hue);
  return { "--bot-hue": hue, "--bot-on-hue": foreground, "--bot-fill": chatFill(hue, foreground) } as CSSProperties;
}

const edge = 192;
const start = { zoom: 1, x: 0, y: 0 };

// Render one decoded frame. Only the crop is transferred, never the source file or EXIF data.
export function PhotoEditor({
  canvas,
  previous,
  ready,
}: {
  canvas: React.RefObject<HTMLCanvasElement | null>;
  previous?: string;
  ready: (value: boolean) => void;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [source, setSource] = useState<ImageBitmap>();
  const [pose, move] = useState(start);
  const [error, warn] = useState("");
  const generation = useRef(0);
  const drag = useRef<{ id: number; x: number; y: number } | null>(null);
  useEffect(
    () => () => {
      generation.current++;
    },
    [],
  );
  useEffect(() => () => source?.close(), [source]);

  async function load(file: File) {
    const run = ++generation.current;
    setSource(undefined);
    ready(false);
    warn("");
    if (
      !["image/png", "image/jpeg", "image/webp"].includes(file.type) ||
      file.size > 4 * 1024 * 1024
    ) {
      warn("请选择不超过 4 MiB 的 JPG、PNG 或 WebP 图片。");
      return;
    }
    try {
      const image = await createImageBitmap(file);
      if (run !== generation.current) {
        image.close();
        return;
      }
      if (image.width * image.height > 12000000 || Math.max(image.width, image.height) > 8192) {
        image.close();
        warn("图片不能超过 1200 万像素，最长边不能超过 8192 像素。");
        return;
      }
      move(start);
      setSource(image);
    } catch {
      if (run === generation.current) warn("图片无法读取，请重新选择。");
    }
  }

  function place(x: number, y: number, zoom = pose.zoom) {
    if (!source) return;
    const clamp = (v: number, size: number) => {
      const limit = (edge * ((zoom * size) / Math.min(source.width, source.height) - 1)) / 2;
      return Math.min(limit, Math.max(-limit, v));
    };
    move({ x: clamp(x, source.width), y: clamp(y, source.height), zoom });
  }
  useLayoutEffect(() => {
    ready(false);
    if (!source) return;
    const ctx = canvas.current?.getContext("2d");
    if (!ctx) {
      warn("当前浏览器无法裁剪图片。");
      return;
    }
    const scale = (edge * pose.zoom) / Math.min(source.width, source.height);
    const w = source.width * scale,
      h = source.height * scale;
    ctx.fillStyle = "#fff";
    ctx.fillRect(0, 0, edge, edge);
    ctx.imageSmoothingQuality = "high";
    ctx.drawImage(source, (edge - w) / 2 + pose.x, (edge - h) / 2 + pose.y, w, h);
    ready(true);
  }, [source, pose, ready, canvas]);

  return (
    <div className="photo-editor">
      <input
        hidden
        ref={input}
        type="file"
        accept="image/jpeg,image/png,image/webp"
        aria-label="选择头像文件"
        onChange={(event) => {
          const file = event.target.files?.[0];
          event.target.value = "";
          if (file) void load(file);
        }}
      />
      {source ? (
        <>
          <canvas
            width={edge}
            height={edge}
            ref={canvas}
            tabIndex={0}
            aria-label="拖动或用方向键调整头像"
            onPointerDown={(event) => {
              if (
                !event.isPrimary ||
                event.button !== 0 ||
                event.currentTarget.closest("fieldset:disabled")
              )
                return;
              event.currentTarget.setPointerCapture(event.pointerId);
              drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY };
            }}
            onPointerMove={(event) => {
              const from = drag.current;
              if (!from || from.id !== event.pointerId) return;
              const ratio = edge / event.currentTarget.clientWidth;
              place(
                pose.x + (event.clientX - from.x) * ratio,
                pose.y + (event.clientY - from.y) * ratio,
              );
              from.x = event.clientX;
              from.y = event.clientY;
            }}
            onLostPointerCapture={() => {
              drag.current = null;
            }}
            onKeyDown={(event) => {
              if (event.currentTarget.closest("fieldset:disabled")) return;
              const direction: Record<string, number[]> = {
                ArrowLeft: [-4, 0],
                ArrowRight: [4, 0],
                ArrowUp: [0, -4],
                ArrowDown: [0, 4],
              };
              const delta = direction[event.key];
              if (!delta) return;
              event.preventDefault();
              place(pose.x + delta[0], pose.y + delta[1]);
            }}
          />
          <small>拖动或用方向键调整位置</small>
          <div className="zoom">
            <button
              type="button"
              aria-label="缩小"
              disabled={pose.zoom <= 1}
              onClick={() => place(pose.x, pose.y, Math.max(1, pose.zoom - 0.1))}
            >
              −
            </button>
            <input
              type="range"
              aria-label="头像缩放"
              min={1}
              max={3}
              step={0.01}
              value={pose.zoom}
              onChange={(e) => place(pose.x, pose.y, Number(e.target.value))}
            />
            <button
              type="button"
              aria-label="放大"
              disabled={pose.zoom >= 3}
              onClick={() => place(pose.x, pose.y, Math.min(3, pose.zoom + 0.1))}
            >
              ＋
            </button>
          </div>
        </>
      ) : previous ? (
        <img className="photo" src={previous} alt="已保存的头像" />
      ) : null}
      <div className="photo-actions">
        <button type="button" onClick={() => input.current?.click()}>
          {source || previous ? "重新选择" : "选择图片"}
        </button>
        {source && (
          <button type="button" onClick={() => move(start)}>
            重新居中
          </button>
        )}
      </div>
      {error && <p role="alert">{error}</p>}
      <small>仅保存裁剪后的静态头像。支持 JPG、PNG、WebP，最大 4 MiB。</small>
    </div>
  );
}
