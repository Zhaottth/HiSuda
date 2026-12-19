import { test, expect, type Page } from "@playwright/test";

const cfg = JSON.parse(process.env.WEB_ACCESS ?? "{}");
const live = process.env.WEB_REAL === "1";
if (
  !cfg.email ||
  !cfg.pin ||
  cfg.url !== "https://localhost:8000" ||
  live !== (cfg.mode === "live")
)
  throw new Error("Expected an isolated T09.03 browser session with matching model mode.");

const button = (p: Page, name: string) => p.getByRole("button", { name, exact: true });
const field = (p: Page) => p.getByLabel("消息", { exact: true });
const row = (p: Page, seq: number) => p.locator('[data-order="' + seq + '"]');
const shot = async (page: Page, name: string) => {
  if (process.env.WEB_SHOTS)
    await page.screenshot({ path: process.env.WEB_SHOTS + "/" + name + ".png" });
};
async function login(p: Page, other = false) {
  await p.goto("/");
  await p.locator("input[name=email]").fill(other ? cfg.otheremail : cfg.email);
  await p.locator("input[name=password]").fill(other ? cfg.otherpassword : cfg.password);
  await button(p, "登录").click();
  if (other) {
    await expect(p.locator(".hello")).toBeVisible();
    return;
  }
  await p.locator("dialog .pick").filter({ hasText: "hisuda" }).click();
  await expect(p.locator(".thread-meta")).toHaveText("已连接");
}

async function send(p: Page, body: string) {
  await field(p).fill(body);
  await button(p, "发送").click();
  await expect(field(p)).toHaveValue("");
}

async function checkProjects(page: Page) {
  const tabs = page.getByRole("navigation", { name: "底部导航" });
  const visit = async (name: string) => tabs.getByRole("button", { name, exact: true }).click();
  await page.setViewportSize({ width: 390, height: 844 });
  await page.locator(".threadhead .back").click();
  await visit("自定义");
  await button(page, "项目").click();
  const project = page.locator(".project-body");
  await expect(project).toContainText("还没有项目");
  await button(page, "与你共享").click();
  await expect(project).toContainText("暂无共享项目");
  await button(page, "新建项目").click();
  const create = button(page, "创建项目");
  await expect(create).toBeDisabled();
  await button(page, "旅行").click();
  await expect(page.getByLabel("项目名称")).toHaveValue("旅行");
  await page.getByLabel("项目名称").fill("杭州周末");
  await shot(page, "76-suda-project-new");
  await create.click();
  await button(page, "新建项目").click();
  await page.getByLabel("项目名称").fill(" 杭州周末 ");
  await expect(create).toBeDisabled();
  await button(page, "取消").click();
  await page.getByLabel("搜索项目").fill("不匹配");
  await expect(project).toContainText("没有匹配的项目");
  await page.getByLabel("搜索项目").fill("");
  const entry = project.locator(".project-row").filter({ hasText: "杭州周末" });
  const touch = await page.context().newCDPSession(page);
  const rect = (await entry.boundingBox())!;
  await touch.send("Input.dispatchTouchEvent", {
    type: "touchStart", touchPoints: [{ x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 }],
  });
  await page.waitForTimeout(610);
  await touch.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
  await touch.detach();
  await expect(page.getByRole("dialog", { name: "项目菜单" })).toBeVisible();
  await button(page, "置顶").click();
  await entry.click();
  await button(page, "移入聊天").click();
  const sheet = page.locator(".project-sheet");
  await expect(sheet).not.toContainText("hisuda");
  await sheet.getByText("数据分析").click();
  await expect(project).toContainText("数据分析");
  await expect(page.locator(".primary-bot:visible")).toHaveCount(0);
  await shot(page, "78-suda-project-chat");
  await project.getByText("数据分析", { exact: true }).click();
  await expect(page.locator(".facebutton")).toContainText("数据分析");
  await page.locator(".threadhead .back").click();
  await visit("自定义");
  await button(page, "项目").click();
  await entry.click();
  await button(page, "数据源").click();
  await button(page, "添加数据源").click();
  await shot(page, "80-suda-add");
  await button(page, "添加文本").click();
  await page.getByLabel("标题（可选）").fill("周末行程");
  await page.getByLabel("文本", { exact: true }).fill("上午在曲院风荷散步。");
  await button(page, "保存").click();
  await expect(project).toContainText("周末行程.txt");
  await button(page, "添加数据源").click();
  const choose = async (names: string[]) => {
    const event = page.waitForEvent("filechooser");
    await button(page, "添加文件（设备或云盘）").click();
    const picker = await event;
    expect(picker.isMultiple()).toBe(true);
    await picker.setFiles(names.map(name => ({
      name, mimeType: "text/plain", buffer: Buffer.alloc(name.endsWith(".csv") ? 32769 : 1200, 65),
    })));
  };
  await choose(["不应保留.md","超限.csv"]);
  await expect(sheet.getByRole("alert")).toContainText("32 KiB");
  await choose(["交通路线.md","行李清单.md"]);
  await expect(project.locator(".project-row")).toHaveCount(3);
  await shot(page, "79-suda-sources");
  for (const name of ["交通路线.md","行李清单.md"]) {
    await project.getByText(name).click();
    await button(page, "从项目移除").click();
  }
  await button(page, "添加数据源").click();
  await button(page, "从空间添加").click();
  await expect(sheet.locator(".project-row")).toHaveCount(3);
  await expect(sheet.getByRole("button", { name: /周末行程/ })).toBeDisabled();
  await page.getByLabel("搜索文件").fill("交通");
  await sheet.getByText("交通路线.md").click();
  await page.getByLabel("搜索文件").fill("");
  await sheet.getByText("行李清单.md").click();
  await shot(page, "81-suda-space");
  await button(page, "添加（2）").click();
  await expect(project.locator(".project-row")).toHaveCount(3);
  await button(page, "返回项目").click();
  await expect(entry).toContainText("1 个聊天 · 3 份资料");
  await shot(page, "77-suda-project-list");
  await visit("聊天");
  await expect(page.locator(".group-heading")).toHaveText(["杭州周末", "未分组"]);
  await visit("自定义");
  await shot(page, "75-suda-custom");
  await button(page, "项目").click();
  await entry.click();
  await page.setViewportSize({ width: 1360, height: 860 });
  await button(page, "数据源").click();
  await shot(page, "82-suda-project-wide");
  await button(page, "项目操作").click();
  await button(page, "项目设置").click();
  await page.getByLabel("项目名称").fill("周末计划");
  await button(page, "保存").click();
  await expect(project.locator("h1")).toHaveText("周末计划");
  await button(page, "项目操作").click();
  await button(page, "删除项目").click();
  await button(page, "取消").click();
  await expect(project.locator(".project-row")).toHaveCount(3);
  await button(page, "项目操作").click();
  await button(page, "删除项目").click();
  await button(page, "确认删除").click();
  await expect(project).toContainText("还没有项目");
  await button(page, "返回自定义").click();
  await button(page, "关闭").click();
  await expect(page.locator(".group-heading")).toHaveCount(0);
  await expect(page.locator(".chatrow")).toHaveCount(4);
  await button(page, "资料空间").click();
  await expect(page.locator(".lib-row")).toHaveCount(3);
  await expect(page.locator(".lib-row").filter({ hasText: "不应保留" })).toHaveCount(0);
  await page.locator(".primary-bot").click();
  await expect(page.locator(".thread-meta")).toHaveText("已连接");
  await expect(row(page, 6)).toBeVisible();
}

async function checkGroups(page: Page) {
  const headings = page.locator(".group-heading");
  const data = page.locator(".chatrow").filter({ hasText: "数据分析" });
  const other = page.locator(".chatrow").filter({ hasText: "信息检索" });
  const menu = page.getByRole("dialog", { name: "会话操作" });
  const right = { button: "right" } as const;
  await expect(headings).toHaveCount(0);
  await data.click(right);
  await expect(menu).toBeVisible();
  await expect(menu.locator(".press-preview")).toHaveCount(0);
  await button(page, "移至").click();
  await button(page, "创建分组").click();
  const name = page.getByLabel("分组名称");
  await name.fill("    ");
  await expect(button(page, "创建")).toBeDisabled();
  await name.fill(" 未分组 ");
  await expect(button(page, "创建")).toBeDisabled();
  await name.fill(" 项目资料 ");
  await button(page, "创建").click();
  await expect(headings).toHaveText(["项目资料", "未分组"]);
  await button(page, "项目资料").click();
  await expect(data).toHaveCount(0);
  await expect(page.locator(".primary-bot")).toHaveCount(1);
  await page.getByLabel("搜索会话").fill("数据分析");
  await expect(data).toBeVisible();
  await page.getByLabel("搜索会话").fill("");
  await expect(data).toHaveCount(0);
  await button(page, "项目资料").click();
  await button(page, "项目资料").press("Shift+F10");
  await expect(button(page, "上移")).toBeDisabled();
  await button(page, "下移").click();
  await expect(headings).toHaveText(["未分组", "项目资料"]);
  await button(page, "项目资料").click(right);
  await expect(button(page, "下移")).toBeDisabled();
  await button(page, "重命名").click();
  await name.fill("资料整理");
  await button(page, "保存").click();
  await other.click(right);
  await button(page, "移至").click();
  await menu.getByRole("button", { name: "资料整理" }).click();
  await button(page, "资料整理").click();
  await expect(data).toHaveCount(0);
  await expect(other).toHaveCount(0);
  await button(page, "资料整理").click();
  for (const chat of [data, other]) {
    await chat.click(right);
    await button(page, "移至").click();
    await menu.getByRole("button", { name: "未分组" }).click();
  }
  await expect(headings).toHaveCount(0);
  await expect(page.locator(".chatrow")).toHaveCount(4);

  await page.setViewportSize({ width: 390, height: 844 });
  await page.locator(".threadhead .back").click();
  const touch = await page.context().newCDPSession(page);
  const press = async (target: typeof data) => {
    await target.scrollIntoViewIfNeeded();
    const rect = (await target.boundingBox())!;
    await touch.send("Input.dispatchTouchEvent", {
      type: "touchStart", touchPoints: [{ x: rect.x + rect.width / 3, y: rect.y + rect.height / 2 }],
    });
    await page.waitForTimeout(610);
    await touch.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
  };
  await press(page.locator(".primary-bot"));
  await expect(menu.locator(".press-preview")).toContainText("杨公堤");
  await expect(button(page, "移动到")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await press(data);
  await expect(menu.locator(".press-preview")).toContainText("暂无消息");
  await button(page, "更多").click();
  await expect(button(page, "复制对话 ID")).toBeVisible();
  await button(page, "更多").click();
  await button(page, "移动到").click();
  await button(page, "资料整理").click();
  await press(button(page, "资料整理"));
  await expect(page.getByRole("dialog", { name: "分组操作" })).toBeVisible();
  await expect(page.locator(".press-preview")).toHaveCount(0);
  await button(page, "删除分组").click();
  await button(page, "取消").click();
  await expect(headings).toHaveCount(2);
  await press(button(page, "资料整理"));
  await button(page, "删除分组").click();
  await button(page, "确认删除").click();
  await expect(headings).toHaveCount(0);
  await expect(page.locator(".chatrow")).toHaveCount(4);
  await touch.detach();
  await page.locator(".primary-bot").click();
  await page.setViewportSize({ width: 1360, height: 860 });
  await row(page, 5).locator(".bubble").click(right);
  await expect(page.locator(".emoji-replies")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await field(page).fill("草稿");
  await row(page, 6).locator(".bubble").click(right);
  await button(page, "更多表情").click();
  await button(page, "贴表情 ✨").click();
  await expect(field(page)).toHaveValue("草稿");
  await expect(row(page, 6).getByRole("button", {name:"取消表情 ✨"})).toBeVisible();
  await expect(page.locator(".reply-draft")).toHaveCount(0);
  await row(page, 6).getByRole("button", {name:"取消表情 ✨"}).click();
  await expect(row(page, 6).locator(".reaction-badge")).toHaveCount(0);
  await field(page).fill("");
}

test("@T09.03 私聊、授权订阅与会话恢复", async ({ page, context }) => {
  const errors: string[] = [];
  const cursors: string[] = [];
  let sends = 0;
  page.on("pageerror", (e) => errors.push(e.name));
  page.on("request", (r) => {
    if (r.url().endsWith("/events")) cursors.push(r.headers()["last-event-id"]?.split(".")[0]);
  });
  await page.route("**/rooms/*/messages", (route) => {
    if (route.request().method() === "POST" && ++sends > (live ? 1 : 4)) return route.abort();
    return route.continue();
  });
  await login(page);
  await expect(page.locator(".primary-bot")).toHaveCount(1);
  await expect(page.locator(".chatrow")).toHaveCount(4);
  await button(page, "收起侧栏").click();
  await button(page, "展开侧栏").click();

  if (live) {
    const before = Date.now();
    await send(
      page,
      "Name four seasons in English, in order starting from Spring. One season per append record. Put a space after each except the last. End every JSON line including seal with LF.",
    );
    await expect(row(page, 2)).toBeVisible({ timeout: 48000 });
    const first = Date.now() - before;
    await expect(row(page, 2)).toHaveAttribute("data-state", "published", { timeout: 48000 });
    const body = row(page, 2).locator(".bubble");
    await expect(body).toContainText(/Spring.*Summer.*(Fall|Autumn).*Winter/is);
    console.log("browser first/complete (ms)", first, Date.now() - before);
    const id = await row(page, 2).getAttribute("data-message");
    await page.reload();
    await expect(row(page, 2)).toHaveAttribute("data-message", id!);
    await expect(page.locator("article")).toHaveCount(2);
    await shot(page, "live");
    expect(sends).toBe(1);
  } else {
    await expect(row(page, 6)).toHaveAttribute("data-state", "published");
    // A quiet HTTP/2 stream must outlive the per-write deadline.
    const connections = cursors.length;
    expect(connections).toBeGreaterThan(0);
    await page.waitForTimeout(2600);
    await expect(page.locator(".thread-meta")).toHaveText("已连接");
    expect(cursors).toHaveLength(connections);
    await checkGroups(page);
    await checkProjects(page);
    expect(sends).toBe(0);
    await expect(page.locator(".headtools button")).toHaveCount(2);
    await button(page, "通话可用性说明").click();
    await expect(page.getByRole("dialog", { name: "通话说明" })).toContainText("尚未开放");
    await button(page, "关闭说明").click();
    await button(page, "更多聊天设置").click();
    await expect(button(page, "动态")).toHaveAttribute("aria-pressed", "true");
    await expect(page.locator(".desktop-activity")).toContainText("搭档的电脑未接入");
    await button(page, "资料库").click();
    await expect(page.locator(".resources")).toBeVisible();
    await button(page, "动态").click();
    await button(page, "管理搭档").click();
    await expect(button(page, "重新同步")).toBeVisible();
    await expect(button(page, "全屏阅读")).toBeVisible();
    await expect(page.locator(".threadhead .lucide-monitor, .threadhead .lucide-panel-right")).toHaveCount(0);
    await expect(page.locator(".facebutton")).toHaveAttribute("aria-expanded", "true");
    await expect(button(page, "拍照")).toHaveCount(0);
    await expect(button(page, "发送")).toBeDisabled();
    const details = page.getByRole("dialog", { name: "搭档详情" });
    await expect(details).toBeVisible();
    await expect(details).toHaveCSS("position", "static");
    await button(page, "查找消息").click();
    await page.getByLabel("查找聊天记录").fill("相机");
    await expect(details.locator(".record")).toHaveCount(1);
    await details.locator(".record").click();
    await expect(row(page, 5)).toBeFocused();
    await page.setViewportSize({ width: 968, height: 800 });
    await expect(details).toHaveCSS("position", "fixed");
    await button(page, "关闭详情").click();
    await page.setViewportSize({ width: 1360, height: 860 });
    await page.locator(".facebutton").click();
    await expect(button(page, "更多聊天设置")).toHaveAttribute("aria-expanded", "true");
    await expect(details).toHaveCount(1);
    await button(page, "管理搭档").click();
    await expect(button(page, "全屏阅读")).toBeVisible();
    await button(page, "管理搭档").click();
    await button(page, "更改头像").click();
    await button(page, "上传").click();
    const picker = page.getByLabel("选择头像文件");
    await picker.setInputFiles({
      name: "broken.png",
      mimeType: "image/png",
      buffer: Buffer.from([1, 2]),
    });
    await expect(page.getByRole("alert")).toContainText("图片无法读取");
    const png = await page.evaluate(() => {
      const node = document.createElement("canvas");
      node.width = 600;
      node.height = 420;
      const ctx = node.getContext("2d")!;
      const sky = ctx.createLinearGradient(0, 0, 0, 420);
      sky.addColorStop(0, "#304091");
      sky.addColorStop(0.5, "#ffa889");
      sky.addColorStop(1, "#f4c893");
      ctx.fillStyle = sky;
      ctx.fillRect(0, 0, 600, 420);
      ctx.fillStyle = "#fff4c4";
      ctx.beginPath();
      ctx.arc(350, 162, 55, 0, Math.PI * 2);
      ctx.fill();
      for (const [i, color] of ["#856495", "#524c85", "#253967", "#162b53"].entries()) {
        ctx.fillStyle = color;
        ctx.beginPath();
        ctx.moveTo(0, 420);
        for (let x = 0; x <= 600; x++)
          ctx.lineTo(
            x,
            218 + i * 46 + 31 * Math.sin(x / (43 + 4 * i) + i * 4) + 10 * Math.cos(x / 17),
          );
        ctx.lineTo(600, 420);
        ctx.fill();
      }
      return node.toDataURL().split(",")[1];
    });
    await picker.setInputFiles({
      name: "sample.png",
      mimeType: "image/png",
      buffer: Buffer.from(png, "base64"),
    });
    const crop = page.locator(".photo-editor canvas");
    await expect(crop).toBeVisible();
    await button(page, "放大").click();
    await crop.press("ArrowLeft");
    await shot(page, "avatar");
    await button(page, "设置头像").click();
    const photo = page.locator(".facebutton img.photo");
    await expect(photo).toBeVisible();
    await expect.poll(() => photo.evaluate((n) => (n as HTMLImageElement).naturalWidth)).toBe(192);
    const ref = await photo.getAttribute("src");
    await page.reload();
    await expect(photo).toHaveAttribute("src", ref!);
    const loginAgain = await context.browser()!.newPage({ baseURL: cfg.url });
    await loginAgain.goto("/");
    await loginAgain.locator("input[name=email]").fill(cfg.email);
    await loginAgain.locator("input[name=password]").fill(cfg.password);
    await button(loginAgain, "登录").click();
    await expect(loginAgain.locator(".facebutton img.photo")).toHaveAttribute("src", ref!);
    await loginAgain.close();
    await expect(page.locator(".primary-bot img.photo")).toHaveAttribute("src", ref!);
    await page.setViewportSize({ width: 390, height: 844 });
    await shot(page, "avatar-mobile");
    const mobileTitle = button(page, "hisuda · 主搭档 · 聊天操作");
    await mobileTitle.locator("img").click();
    const menu = details;
    await expect(menu.locator(".detail-views")).toHaveCount(0);
    await expect(menu.locator(".resources")).toContainText("电脑未接入");
    await expect(menu.getByText("定时任务")).toBeVisible();
    await button(page, "管理搭档").click();
    await expect(menu.getByRole("button", { name: "查找消息" })).toBeVisible();
    await expect(menu).toBeVisible();
    await expect(menu.getByRole("button", { name: "重新同步" })).toBeVisible();
    await expect(menu.getByText(/退出登录|聊天设置|聊天记录|头像动效/)).toHaveCount(0);
    await button(page, "管理搭档").click();
    await button(page, "编辑").click();
    await button(page, "重置").click();
    await button(page, "设置头像").click();
    await expect(photo).toHaveCount(0);
    await page.reload();
    await expect(page.locator(".facebutton .avatar-pose")).toBeVisible();
    await page.setViewportSize({ width: 1360, height: 860 });
    await button(page, "深色模式").click();
    await page.locator(".facebutton").click();
    await button(page, "更改头像").click();
    await expect(page.locator(".shapegrid button")).toHaveCount(12);
    await expect(page.locator(".body-colors button")).toHaveCount(12);
    await shot(page, "looks");
    await button(page, "关闭").click();
    await button(page, "关闭详情").click();
    await button(page, "浅色模式").click();
    for (const width of [320, 390, 430]) {
      await page.setViewportSize({ width, height: 844 });
      await expect(page.locator(".threadhead .back")).toHaveAttribute("aria-label", "全部聊天");
      await expect(page.locator(".threadhead")).toHaveCSS("position", "absolute");
      await expect(page.locator(".threadhead button")).toHaveCount(4);
      await expect(page.locator(".threadhead .lucide-ellipsis")).toHaveCount(0);
      await expect(button(page, "通话可用性说明")).toHaveCSS("width", "44px");
      await expect(button(page, "自动朗读可用性说明")).toHaveCSS("width", "44px");
      await button(page, "自动朗读可用性说明").click();
      await expect(page.getByRole("dialog", { name: "自动朗读说明" })).toContainText("尚未开放");
      await button(page, "关闭说明").click();
      const size = await mobileTitle.boundingBox();
      expect(Math.abs(size!.x + size!.width / 2 - width / 2)).toBeLessThan(1);
      expect(await page.locator(".thread").evaluate((el) => el.scrollWidth - el.clientWidth)).toBe(
        0,
      );
      const buttons = page.locator(".compose-line > button");
      await expect(button(page, "拍照")).toHaveCSS("width", "44px");
      await expect(button(page, "发送")).toHaveCount(0);
      await expect(buttons.nth(1)).toHaveAttribute("aria-label", "拍照");
      await expect(buttons.last()).toHaveAttribute("aria-label", "从文件导入文字");
      await field(page).fill("1111");
      await expect(button(page, "拍照")).toHaveCount(0);
      await expect(buttons.nth(1)).toHaveAttribute("aria-label", "从文件导入文字");
      await expect(buttons.last()).toHaveAttribute("aria-label", "发送");
      await expect(button(page, "发送")).toBeEnabled();
      await expect(button(page, "发送")).toHaveCSS("width", "44px");
      await expect(button(page, "发送")).toHaveCSS("border-top-width", "7px");
      await field(page).fill("");
    }
    await page.setViewportSize({ width: 390, height: 844 });
    const camera = page.getByLabel("选择拍摄的照片");
    await expect(camera).toHaveAttribute("capture", "environment");
    const chooser = page.waitForEvent("filechooser");
    await button(page, "拍照").click();
    await (await chooser).setFiles({ name: "bad.jpg", mimeType: "image/jpeg", buffer: Buffer.from([0]) });
    await expect(page.getByRole("alert")).toContainText("无法读取这张照片");
    const again = page.waitForEvent("filechooser");
    await button(page, "重拍").click();
    await (await again).setFiles({ name: "sample.png", mimeType: "image/png", buffer: Buffer.from(png, "base64") });
    const preview = page.getByRole("dialog", { name: "照片预览" });
    await expect(preview.locator("img")).toBeVisible();
    await expect(preview.getByRole("link")).toHaveAttribute("href", /^blob:/);
    await shot(page, "phone-photo");
    await button(page, "关闭照片").click();
    await expect(preview).toHaveCount(0);
    await expect(field(page)).toHaveValue("");
    expect(sends).toBe(0);
    await field(page).fill("尚未发送");
    await mobileTitle.locator(".avatar").click();
    await expect(menu).toBeVisible();
    for (const width of [390, 320, 430]) {
      await page.setViewportSize({ width, height: 844 });
      await expect.poll(async () => {
        const box = await menu.boundingBox();
        return Math.abs(box!.x + box!.width / 2 - width / 2);
      }).toBeLessThan(1);
    }
    await page.keyboard.press("Escape");
    await expect(mobileTitle).toBeFocused();
    await expect(field(page)).toHaveValue("尚未发送");
    await field(page).fill("");
    await page.setViewportSize({ width: 390, height: 844 });
    await page.locator(".threadhead .back").click();
    const tabs = page.getByRole("navigation", { name: "底部导航" });
    await expect(tabs.locator("button")).toHaveCount(4);
    const baseline = await tabs.boundingBox();
    let visits = 0;
    for (const label of ["自定义", "资料空间", "设置", "资料空间", "聊天"]) {
      await tabs.getByRole("button", { name: label, exact: true }).click();
      await expect(tabs.locator('[aria-current="page"]')).toHaveText(label);
      expect(await tabs.boundingBox()).toEqual(baseline);
      if (label === "自定义") {
        await page.getByText("定时任务", { exact: true }).click();
        await expect(page.locator(".personal details[open]")).toContainText("尚未开放");
        await page.getByRole("button", { name: /主搭档头像/ }).click();
        await expect(page.locator(".shapegrid button")).toHaveCount(12);
        await button(page, "关闭").click();
      }
      if (label === "资料空间") {
        const query = page.getByLabel("搜索资料");
        await expect(query).toBeVisible();
        await expect(query).toHaveValue(visits++ ? "本页资料" : "");
        await query.fill("本页资料");
      }
      if (label === "设置") {
        const motion = page.getByLabel("头像动效", { exact: true });
        const was = await motion.isChecked();
        await motion.click();
        await expect(motion).toBeChecked({ checked: !was });
        await motion.click();
        await expect(motion).toBeChecked({ checked: was });
      }
    }
    await page.locator(".chatrow").filter({ hasText: "数据分析" }).click();
    await expect(button(page, "返回会话")).toBeVisible();
    await expect(page.locator(".threadhead")).not.toHaveAttribute("data-primary", "true");
    await page.locator(".facebutton .partner-name").click();
    await button(page, "管理搭档").click();
    await expect(button(page, "设为主搭档")).toBeVisible();
    await expect(button(page, "回主搭档")).toBeVisible();
    await page.keyboard.press("Escape");
    await button(page, "返回会话").click();
    await page.locator(".primary-bot").click();
    await expect(page.locator(".thread-meta")).toHaveText("已连接");
    await row(page, 6).locator(".bubble").click({ button: "right" });
    await button(page, "回复").click();
    await send(page, "断网测试");
    await expect(row(page, 7).locator(".reply-ref")).toHaveCount(1);
    await expect(row(page, 8)).toHaveAttribute("data-state", "streaming");
    const id = await row(page, 8).getAttribute("data-message");
    const previous = Number(cursors.at(-1));
    await context.setOffline(true);
    await expect(page.locator(".thread-meta")).toContainText("重连");
    await expect(row(page, 8).locator(".bubble")).toHaveText("可以。先沿着湖边散步，");
    await page.waitForTimeout(2200); // Let the peer commit both the suffix and terminal while offline.
    await context.setOffline(false);
    await expect(row(page, 8)).toHaveAttribute("data-state", "published");
    await expect(row(page, 8)).toHaveAttribute("data-message", id!);
    await expect(row(page, 8)).toContainText("再去附近的小店坐坐。");
    expect(Number(cursors.at(-1))).toBeGreaterThan(previous);
    expect(sends).toBe(1);

    await send(page, "中断测试");
    await expect(row(page, 10)).toHaveAttribute("data-state", "interrupted");
    await expect(row(page, 10)).toContainText("已中断");
    const interrupted = await row(page, 10).getAttribute("data-message");
    await shot(page, "interrupt");
    await send(page, "空答测试");
    await expect(row(page, 11)).toContainText("空答测试");
    await page.setViewportSize({ width: 1360, height: 860 });
    await expect(page.locator(".primary-bot .reply-hint")).toHaveCount(0);
    await send(page, "换个建议");
    await expect(page.locator(".primary-bot .reply-hint")).toHaveText("正在回复");
    await shot(page, "reply-hint");
    await expect(row(page, 12)).toHaveClass(/mine/);
    await expect(row(page, 13)).toHaveAttribute("data-state", "published");
    await expect(row(page, 13)).not.toHaveAttribute("data-message", interrupted!);
    await expect(page.locator(".primary-bot .reply-hint")).toHaveCount(0);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.reload();
    await expect(row(page, 10)).toHaveAttribute("data-message", interrupted!);
    await expect(row(page, 10)).toContainText("只收到前半句");
    await expect(page.locator("article")).toHaveCount(13);
    await expect(page.locator(".bubble:empty")).toHaveCount(0);

    const tab = await context.newPage();
    await tab.goto("/");
    await expect(row(tab, 13)).toBeVisible();
    await field(tab).fill("第二页的草稿");
    await field(page).fill("切换前的草稿");
    await mobileTitle.locator(".partner-name").click();
    await button(page, "关闭详情").click();
    await page.locator(".threadhead .back").click();
    await button(page, "设置").click();
    await button(page, "退出登录").click();
    await expect(button(tab, "登录")).toBeVisible();
    await expect(button(page, "登录")).toBeEnabled();
    await page.setViewportSize({ width: 1360, height: 860 });
    await login(page, true);
    await tab.reload();
    for (const p of [page, tab]) {
      await expect(p.locator(".hello")).toBeVisible();
      await expect(p.locator("article,.chatrow,textarea")).toHaveCount(0);
      await expect(p.locator("body")).not.toContainText("草稿");
      expect(await p.evaluate(() => localStorage.length + sessionStorage.length)).toBe(0);
    }
    await button(page, "资料空间").click();
    await expect(page.locator(".library")).toBeVisible();
    await expect(page.locator(".lib-row")).toHaveCount(0);
    await button(page, "资料空间").click();
    let creates = 0;
    const avatarKeys: string[] = [];
    page.on("request", (r) => {
      if (r.url().endsWith("/api/bots") && r.method() === "POST") creates++;
      if (r.url().endsWith("/avatar") && r.method() === "PATCH")
        avatarKeys.push(r.headers()["idempotency-key"]);
    });
    await button(page, "创建苏打搭档").click();
    await expect(button(page, "创建")).toBeDisabled();
    await page.getByLabel("搭档名称").fill("   ");
    await expect(button(page, "创建")).toBeDisabled();
    await button(page, "取消").click();
    expect(creates).toBe(0);
    await button(page, "创建苏打搭档").click();
    await page.getByLabel("搭档名称").fill("周末向导");
    await button(page, "圆角三角").click();
    await button(page, "青色").click();
    await expect(page.locator(".bot-preview .avatar-skin")).toHaveAttribute("fill", "#13b7a2");
    await expect(page.locator(".shapegrid button")).toHaveCount(12);
    await expect(page.locator(".body-colors button")).toHaveCount(12);
    await page.route("**/api/bots/*/avatar", route => route.abort(), { times: 1 });
    await button(page, "创建").click();
    await expect(page.locator(".create-bot [role=alert]")).toContainText("搭档已创建");
    await expect(page.getByLabel("搭档名称")).not.toBeEditable();
    await button(page, "原键核对").click();
    await expect(page.locator(".facebutton")).toContainText("周末向导");
    await expect(page.locator(".primary-bot")).toHaveCount(1);
    await page.reload();
    await expect(page.locator(".facebutton .avatar-skin")).toHaveAttribute("fill", "#13b7a2");
    await expect(page.locator(".facebutton .avatar")).toHaveAttribute("aria-label", "圆角三角 搭档");
    expect(creates).toBe(1);
    expect(avatarKeys).toHaveLength(2);
    expect(avatarKeys[0]).toBeTruthy();
    expect(avatarKeys[0]).toBe(avatarKeys[1]);
    expect(sends).toBe(4);
  }
  expect(errors).toEqual([]);
});
