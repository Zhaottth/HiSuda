// 独立临时浏览器，只访问本轮 HTTPS 与 WSS。验收截图不进仓库。
const { chromium } = require("../../web/node_modules/@playwright/test");
const fs = require("node:fs");
const path = require("node:path");
async function main() {
  const browser = await chromium.launch({ channel: "chrome", headless: true });
  let phase = "load";
  try {
    const locale = process.argv[3] || "zh-CN";
    const text = (cn, tw, en) =>
      locale === "zh-TW" ? tw : locale === "en" ? en : cn;
    const ctx = await browser.newContext({
      ignoreHTTPSErrors: true,
      locale,
      viewport: { width: 1440, height: 960 },
    });
    await ctx.addCookies(JSON.parse(fs.readFileSync(0, "utf8")));
    const p = await ctx.newPage();
    p.on("websocket", (s) => {
      let n = 0;
      s.on("framereceived", (f) => {
        if (n++ < 6) console.log("rfb", f.payload.length);
      });
      s.on("close", () => console.log("closed", n));
    });
    p.on("console", (msg) => {
      if (msg.type() === "error") console.log("browser error");
    });
    p.on("pageerror", (err) => console.log("error", err.name));

    p.setDefaultTimeout(9000);
    const dir = path.join(process.env.LOCALAPPDATA, "HiSuda", "V2-18");
    const shot = (name) =>
      p.screenshot({ path: path.join(dir, name + ".png") });
    p.on("response", (r) => {
      if (r.status() >= 400)
        console.log(
          "response",
          r.status(),
          new URL(r.url()).pathname.split("/")[2],
        );
    });
    await p.goto("https://localhost:8000/");
    phase = "primary";
    await p.locator(".pick").first().click();
    phase = "detail";
    await p.locator('button[aria-label$="搭档详情"]').click();
    phase = "computer";
    await p
      .getByRole("button", {
        name: text("搭档的电脑", "搭檔的電腦", "Companion computer"),
        exact: false,
      })
      .click();
    phase = "noVNC";
    const rendered = () =>
      p.waitForFunction(() => {
        const c = document.querySelector(".desk-screen canvas");
        return (
          c?.width === 1920 &&
          c.height === 1080 &&
          c.getContext("2d")?.getImageData(10, 10, 1, 1).data[3] === 255
        );
      });
    await rendered();
    if (process.argv[2] === "skyspeed") {
      phase = "keyframe mode";
      const panel = p.getByRole("dialog");
      const arm = panel.getByRole("button", {name: "同意并开启加速"});
      if (await arm.isVisible()) throw Error();
      await panel.getByRole("button", { name: "更多选项" }).click();
      const speed = panel.getByLabel("操作速度");
      await speed.selectOption("fast");
      await shot("09-speed");
      phase = "arm once";
      await arm.click();
      await panel.getByText(/等待私聊/).waitFor();
      await panel.getByText(/0 tokens/).waitFor();
      await panel.getByRole("button", {name: "结束协作"}).click();
      await arm.waitFor();
      return;
    }
    if (process.argv[2] === "linked") {
      phase = "linked task";
      if (
        (await p.getByRole("button", { name: "分析当前画面" }).count()) ||
        (await p.locator(".sky-job,select[aria-label=关联任务]").count())
      )
        throw Error();
      const menu = p.getByRole("button", { name: "更多选项" });
      await menu.click();
      const confirm = p.getByRole("button", { name: "仅看图，不操作" });
      let attempts = 0;
      p.on("request", (req) => {
        if (req.method() === "POST" && req.url().endsWith("/skydive/sessions"))
          attempts++;
      });
      // 无原生弹窗处理器时也能看到范围。取消不占额度，确认后仍需单次送帧。
      const allow = p.getByRole("button", { name: "同意并开启", exact: true });
      await confirm.click();
      await allow.waitFor();
      await p.getByText(/仅授权这台云电脑/).waitFor();
      if (attempts) throw Error();
      await p.getByRole("button", { name: "取消", exact: true }).click();
      await allow.waitFor({ state: "hidden" });
      if (attempts) throw Error();
      await shot("08-linked");
      phase = "reserve once";
      await confirm.click();
      await allow.click();
      const stop = p.getByRole("button", { name: "结束协作" });
      await stop.waitFor();
      await p.getByText("Skydive · 仅分析", { exact: true }).waitFor();

      await p.getByText(/已开启，尚未发送画面/).waitFor();
      if (attempts !== 1) throw Error();
      await p.getByLabel("关闭画面").click();
      await p.getByRole("button", { name: /搭档的电脑/ }).click();
      await menu.click();
      await stop.click();
      await confirm.waitFor();

      if (attempts !== 1) throw Error();
      console.log("linked task, cancel, single hold, reopen, stop");
      return;
    }
    if (process.argv[2] === "apps") {
      phase = "powered on";
      const panel = p.getByRole("dialog", {
        name: text("云电脑", "雲端電腦", "Cloud computer"),
      });
      const button = (name) => panel.getByRole("button", { name, exact: true });
      await panel
        .getByText(text("已开机", "已開機", "Running"), { exact: true })
        .waitFor();
      if (
        (await panel.getByLabel("任务编号").count()) ||
        (await panel.getByLabel("任务修订号").count())
      )
        throw Error();
      if (await button(text("浏览器", "瀏覽器", "Browser")).count())
        throw Error();
      await shot("04-desktop" + (locale === "zh-CN" ? "" : "-" + locale));
      await button(text("取得控制权", "取得控制權", "Take control")).waitFor();
      if (locale !== "zh-CN") {
        await button(text("更多选项", "更多選項", "More options")).click();
        await button(
          text("回到私聊派任务", "回到私聊指派任務", "Assign in chat"),
        ).waitFor();
        console.log("locale verified", locale);
        return;
      }
      await button("取得控制权").click();
      await panel.getByText("你正在操作").waitFor();
      await rendered();
      // 读取实际 RFB 像素变化，保存各应用画面供人工复核。
      for (const [name, file] of [
        ["浏览器", "05-browser"],
        ["终端", "06-terminal"],
        ["文件管理", "07-files"],
      ]) {
        phase = name;
        const sample = () => {
          const c = document.querySelector(".desk-screen canvas");
          const ctx = c.getContext("2d"),
            out = [];
          for (let y = 40; y < 980; y += 40)
            for (let x = 40; x < 1880; x += 40)
              out.push(ctx.getImageData(x, y, 1, 1).data.slice(0, 3).join(","));
          return out;
        };
        const before = await p.evaluate(sample);
        const response = p.waitForResponse(
          (r) =>
            r.url().endsWith("/desktop") &&
            r.request().postDataJSON()?.action === "input",
        );
        await panel
          .getByLabel("云电脑输入")
          .press({ 浏览器: "F6", 终端: "F7", 文件管理: "F8" }[name]);
        if (!(await response).ok()) throw Error();
        const deadline = Date.now() + (file === "05-browser" ? 12000 : 6000);
        while (
          (await p.evaluate(sample)).filter((v, i) => v !== before[i]).length <=
          65
        ) {
          if (Date.now() >= deadline) throw Error();
          await p.waitForTimeout(150);
        }
        // Chrome 崩溃也会触发短暂重绘。新标签页须持续可见，再切换到终端。
        if (file === "05-browser") {
          // 排除启动白屏。新标签页中央须出现彩色内容，窗口外的任务栏不计。
          const visible = () =>
            p.evaluate(() => {
              const c = document.querySelector(".desk-screen canvas");
              const row = c.getContext("2d").getImageData(320, 180, 1280, 600);
              let white = 0,
                red = 0,
                green = 0;
              for (let i = 0; i < row.data.length; i += 16) {
                const r = row.data[i],
                  g = row.data[i + 1],
                  b = row.data[i + 2];
                if (r > 245 && g > 245 && b > 245) white++;
                if (r > 200 && g < 120 && b < 120) red++;
                if (g > 130 && r < 90 && b < 135) green++;
              }
              return white > 120000 && red > 25 && green > 25;
            });
          while (!(await visible())) {
            if (Date.now() >= deadline) throw Error("Chrome not visible");
            await p.waitForTimeout(150);
          }
          await p.waitForTimeout(1200);
          if (!(await visible())) throw Error("Chrome disappeared");
          console.log("Linux Chrome new tab remained visible");
        } else await p.waitForTimeout(800);
        await shot(file);
      }
      await button("仅观看").click();
      await panel
        .locator('.desk-switch button[aria-pressed="true"]')
        .filter({ hasText: "仅观看" })
        .waitFor();
      await button("更多选项").click();
      await button("回到私聊派任务").click();
      await panel.waitFor({ state: "hidden" });
      await p.waitForFunction(
        () => document.activeElement?.getAttribute("aria-label") === "消息",
      );
      console.log(
        "offline apps: desktop, browser, terminal, files, return, compose",
      );
      return;
    }
    phase = "fullscreen";
    const full = p.getByRole("button", { name: "全屏", exact: true });
    await full.click();
    await p.waitForFunction(() =>
      document.fullscreenElement?.classList.contains("computer-stage"),
    );
    await rendered();
    await full.click();
    await p.waitForFunction(() => !document.fullscreenElement);
    await shot("01-control");
    phase = "return";
    await p.getByRole("button", { name: "仅观看" }).click();
    await p
      .locator('.desk-switch button[aria-pressed="true"]')
      .filter({ hasText: "仅观看" })
      .waitFor();
    await rendered();
    await shot("02-watch");
    phase = "login guard";
    await p.getByRole("button", { name: "更多选项" }).click();
    await p.getByRole("button", { name: "进入登录保护" }).click();
    await p.getByText("登录保护", { exact: true }).waitFor();
    await rendered();
    await shot("03-protected");
    await p.getByRole("button", { name: "仅观看" }).click();
    await p
      .locator('.desk-switch button[aria-pressed="true"]')
      .filter({ hasText: "仅观看" })
      .waitFor();
    console.log("Chrome HTTPS noVNC RFB 1920x1080 returned");
  } catch {
    console.error("desktop browser failed at", phase);
    process.exitCode = 1;
  } finally {
    await browser.close();
  }
}
main().catch(() => {
  console.error("Chrome unavailable");
  process.exitCode = 1;
});
