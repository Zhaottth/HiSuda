// 仅隔离测试账号。只向私聊派发一次，不从页面注入桌面动作。
const { chromium } = require("../../web/node_modules/@playwright/test");
const fs = require("node:fs");
async function verify() {
  const cfg = JSON.parse(fs.readFileSync(0, "utf8"));
  const browser = await chromium.launch({
    channel: "chrome",
    headless: true,
    args: ["--ignore-certificate-errors-spki-list=" + cfg.pin],
  });
  const ctx = await browser.newContext({
    locale: "zh-CN",
    viewport: { width: 1640, height: 1080 },
  });
  await ctx.addCookies(cfg.chat);
  const p = await ctx.newPage();
  fs.mkdirSync(process.env.LOCALAPPDATA + "/HiSuda/V2-18", { recursive: true });
  const shot = (tag) =>
    p.screenshot({
      path:
        process.env.LOCALAPPDATA +
        "/HiSuda/V2-18/" +
        cfg.mode +
        "-" +
        tag +
        ".png",
    });
  let phase = "chat",
    sky = 0;
  p.setDefaultTimeout(9000);
  p.on("request", (r) => {
    if (r.url().includes("/skydive/sessions") && r.method() === "POST") sky++;
  });
  try {
    await p.goto("https://localhost:8000/");
    await p.locator(".pick").filter({ hasText: cfg.target }).first().click();
    const field = p.getByRole("textbox", { name: "消息" });
    phase = "send";
    const local = cfg.mode === "interrupt-local";
    await field.fill(
      local ? "请查看云电脑桌面。" : "打开 Chrome，点击搜索框并输入 hello",
    );
    await field.press("Enter");
    console.log("sent once");
    phase = "task";
    const card = p.locator(".task-box").last();
    await card.waitFor({ timeout: cfg.mode.startsWith("local") ? 45000 : 20000 });
    await shot("chat");
    phase = "desktop";
    await p.locator('button[aria-label$="搭档详情"]').click();
    await p.locator(".computer-preview canvas").waitFor({ timeout: 36000 });
    await p.locator(".computer-card").click();
    await p.locator(".desk-screen canvas").waitFor();
    console.log("watching");
    phase = "observe";
    if (cfg.mode.startsWith("interrupt")) {
      await card
        .getByText(local ? /查看桌面/ : /点击|输入文字|按键/)
        .first()
        .waitFor({ state: "attached", timeout: 60000 });
      const start = Date.now();
      await p.getByRole("button", { name: "取得控制权" }).click();
      await p.getByText("你正在操作", { exact: true }).waitFor();
      console.log("take ms", Date.now() - start);
      await p.locator(".desk-screen canvas").waitFor();
      await p.waitForTimeout(700);
      await shot("manual");
      await p.getByRole("button", { name: "仅观看" }).click();
      await p.getByRole("button", { name: "取得控制权" }).waitFor();
      await p.waitForFunction(
        () =>
          document
            .querySelector(".desk-switch button")
            ?.getAttribute("aria-pressed") === "true",
      );
      await p.waitForTimeout(5200);
      await card.getByText(/自动操作已中断/).waitFor({ state: "attached" });
    } else {
      await card
        .getByText(/已完成 1 \/ 1|执行失败|等待核实|失败|仍待核实|费用上限/)
        .first()
        .waitFor({ state: "attached", timeout: cfg.mode.startsWith("local") ? 155000 : 97000 });
      await p.waitForTimeout(950);
    }
    await shot("screen");
    await p.getByRole("button", { name: "关闭画面" }).click();
    await shot("result");
    if (!cfg.mode.startsWith("interrupt"))
      await card
        .getByText(/已完成 1 \/ 1/)
        .first()
        .waitFor({ timeout: 1600 });
    console.log("Skydive posts", sky);
    if (sky) throw Error();
  } catch (e) {
    console.log("failed", phase, e.name);
    await shot("failed");
    throw e;
  } finally {
    await browser.close();
  }
}
verify().catch(() => {
  process.exitCode = 1;
});
