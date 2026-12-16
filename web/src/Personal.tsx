import {
  AppWindow, AudioLines, Bell, BookOpen, CalendarDays, FolderOpen, ChevronLeft, ChevronRight, CircleUserRound, Paintbrush,
  Clock3, ContactRound, Database, Globe, Heart, KeyRound, ListChecks, LockKeyhole, LogOut, Mail,
  MapPin, Monitor, Palette, Plug, RefreshCw, ShieldCheck, Smile, X, type LucideIcon,
} from "lucide-react";
import { useEffect, useRef, type ReactNode } from "react";
import "./personal.css";

// Only describe the current client's access. No permission probes or external requests.
const groups: [LucideIcon, string, string, string][][] = [
  [
    [Plug, "插件", "#00ae9e", "当前版本没有接入外部插件。打开这里不会连接应用或授予权限。"],
    [BookOpen, "记忆", "#ef8513", "头像和主搭档是账户偏好。当前还不能在这里查看、导入或修改搭档的记忆。"],
    [Smile, "行为", "#209fea", "当前支持选择主搭档和修改外观。头像动效可在设置里关闭，不会改变回复内容。"],
    [Clock3, "定时任务", "#895be8", "定时任务尚未开放。此处没有创建或启用计划。"],
  ],
  [
    [Mail, "电子邮箱", "#84909f", "登录邮箱只用于身份验证，未连接收件箱。"],
    [CalendarDays, "日历", "#278cd6", "当前没有接入系统日历，无法读取或写入日程。"],
    [ContactRound, "联系人", "#5182ed", "当前没有接入通讯录。"],
    [ListChecks, "提醒事项", "#9852d8", "当前没有接入系统提醒事项，也不会创建提醒。"],
    [KeyRound, "密码", "#9260d8", "这里不读取密码库。请不要把密码或验证码粘贴到聊天中。"],
    [Heart, "健康", "#ec3666", "当前没有接入设备的健康数据。"],
  ],
  [
    [Monitor, "设备", "#208be9", "尚未接入搭档电脑和设备控制。"],
    [AppWindow, "浏览器", "#0ca1c4", "当前网页只提供聊天和本页资料整理，不控制其他标签页。"],
    [MapPin, "位置", "#70af33", "当前不会请求定位或读取经纬度。"],
  ],
];

function Info({ icon: Icon, name, description, color }: {
  icon: LucideIcon;
  name: string;
  description: string;
  color?: string;
}) {
  return (
    <details>
      <summary>
        <Icon style={{ color }} />
        <span>{name}</span>
        <ChevronRight size={16} />
      </summary>
      <p>{description}</p>
    </details>
  );
}

export function Personal({
  custom, mobile, close, appearance, motion, prediction, theme, onCustom, projects, refresh, logout, error,
}: {
  custom: boolean;
  mobile: boolean;
  close: () => void;
  appearance?: ReactNode;
  motion: ReactNode;
  prediction: ReactNode;
  theme: ReactNode;
  onCustom: () => void;
  projects: () => void;
  refresh: () => void;
  logout: () => void;
  error: string;
}) {
  const title = custom ? "自定义" : "设置";
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    heading.current?.focus({ preventScroll: true });
  }, [custom, mobile]);
  const content = (
    <div className="personal-content" key={title}>
      <header>
        <button className="icon" aria-label={mobile ? "返回列表" : "关闭"} onClick={close}>
          {mobile ? <ChevronLeft /> : <X />}
        </button>
        <h1 ref={heading} tabIndex={-1}>{title}</h1>
      </header>
      {error && <p role="alert">{error}</p>}
      {custom ? (
        <>
          {appearance && <section>{appearance}</section>}
          <section>
            <button onClick={projects} aria-label="项目">
              <FolderOpen color="#2387ee" /><span>项目<small>整理聊天和数据源</small></span><ChevronRight />
            </button>
          </section>
          {groups.map((rows) => (
            <section key={rows[0][1]}>
              {rows.map(([icon, name, color, description]) => (
                <Info key={name} icon={icon} name={name} color={color} description={description} />
              ))}
            </section>
          ))}
          <p>点开各项查看当前支持范围。不会请求权限。</p>
        </>
      ) : (
        <>
          <section>
            <div><CircleUserRound /><span>账户</span><small>已登录</small></div>
            <Info icon={ShieldCheck} name="账户安全与登录" description="退出登录会结束当前会话，并清除本页的私聊内容和草稿。"/>
          </section>
          <section>
            <button onClick={onCustom}><Palette /><span>自定义<small>项目、搭档外观、记忆与定时任务</small></span><ChevronRight /></button>
          </section>
          {prediction}
          <section>
            <div><Paintbrush /><span>外观</span>{theme}</div>
            {motion}
            <div><Globe /><span>设备时区</span><small>{Intl.DateTimeFormat().resolvedOptions().timeZone}</small></div>
            <button onClick={refresh}><RefreshCw /><span>刷新会话</span></button>
          </section>
          <section>
            <Info icon={Bell} name="通知" description="当前只显示应用内未读标记，不发送系统推送。" />
            <Info icon={AudioLines} name="语音" description="输入框的麦克风提供系统听写说明。实时通话和自动朗读尚未开放。" />
            <Info icon={LockKeyhole} name="隐私与权限" description="拍照只在本机预览。设置静态头像时，确认后才会提交裁剪结果。" />
            <Info icon={Database} name="存储与数据" description="本页项目、导入资料和草稿只在本页暂存，刷新或退出后不保留。已发送的消息由服务器保存。" />
          </section>
          <section>
            <button className="signout" onClick={logout}><LogOut /><span>退出登录</span></button>
          </section>
        </>
      )}
    </div>
  );
  return mobile ? (
    <main aria-label={title} className="personal">{content}</main>
  ) : (
    <dialog
      aria-label={title}
      className="personal"
      ref={(el) => { if (el && !el.open) el.showModal(); }}
      onCancel={close}
    >
      {content}
    </dialog>
  );
}
