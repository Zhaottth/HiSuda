import {test, expect, type Page} from "@playwright/test";

const cfg = JSON.parse(process.env.WEB_ACCESS ?? "{}");
const live = cfg.mode === "prediction-live";
const field = (p:Page) => p.getByRole("textbox",{name:"消息",exact:true});
const button = (p:Page,name:string)=>p.getByRole("button",{name,exact:true});
const hint = (p:Page)=>p.locator(".accept-tab, .suggestion button:first-child");

async function settings(page:Page, enabled:boolean) {
  await button(page,"设置").click();
  const pref = page.getByRole("checkbox",{name:"下一句建议"});
  await expect(pref).toBeChecked({checked: !enabled});
  await pref.click();
  await expect(pref).toBeChecked({checked:enabled});
  const stats = page.getByRole("checkbox",{name:"建议使用统计"});
  await stats.click();
  await expect(stats).toBeChecked({checked:enabled});
  await page.getByRole("dialog",{name:"设置"}).getByRole("button",{name:"关闭", exact:true}).click();
  await expect(page.locator(".thread-meta")).toHaveText("已连接");
}

async function shot(page:Page,name:string) {
  if(process.env.WEB_SHOTS) await page.screenshot({path:process.env.WEB_SHOTS+"/"+name+".png"});
}

test("@T09.04 已发布答复、独立预测与显式发送", async ({page})=>{
  if(!cfg.email || !cfg.pin || cfg.url!=="https://localhost:8000" ||
     !["prediction","prediction-live"].includes(cfg.mode) || live!==(process.env.PREDICTION_LIVE==="1"))
    throw new Error("expected isolated prediction session");
  const single=live && cfg.single==="true";
  const isolated=single && cfg.isolated==="true";
  if (isolated !== (process.env.PREDICTION_CASE==="isolated")) throw new Error("wrong prediction scenario");
  const maxCalls=live?(single?1:2):9;
  let sends=0,requests=0;
  const errors:string[]=[];
  const timeline:number[]=[];
  const start=Date.now();
  page.on("pageerror",e=>errors.push(e.name));
  page.on("response",res=>{
    if (res.url().includes("composer-predictions") && !res.ok()) errors.push("prediction status " + res.status());
  });
  await page.route("**/rooms/*/messages", route=>{
    if(route.request().method()==="POST" && ++sends>maxCalls)return route.abort();
    return route.continue();
  });
  await page.route("**/rooms/*/composer-predictions",route=>{
    const payload = route.request().postDataJSON();
    expect(Object.keys(payload).sort()).toEqual(["answer_message_id","answer_revision","editor_nonce","version"]);
    if(++requests>maxCalls)return route.abort();
    timeline.push(Date.now()-start);
    return route.continue();
  });
  await page.goto("/");
  await page.locator("input[name=email]").fill(cfg.email);
  await page.locator("input[name=password]").fill(cfg.password);
  await button(page,"登录").click();
  await page.locator("dialog .pick").filter({hasText:"hisuda"}).click();
  await expect(page.locator(".thread-meta")).toHaveText("已连接");
  await settings(page,true);
  await expect(hint(page)).toHaveCount(0);
  const input=field(page);
  const send=async(body:string,shown=true)=>{
    const before=requests;
    const seq=(live?0:6)+2*(sends+1);
    await input.fill(body);
    await input.press("Enter");
    await expect(input).toHaveValue("");
    await expect(page.locator('[data-order="'+seq+'"]')).toHaveAttribute("data-state","published",{timeout:48000});
    if(shown){
      if (single) console.log("main answer visible (ms)",Date.now()-start);
      try {
        await expect(hint(page)).toBeVisible({timeout:3300});
      } catch (error) {
        if (single) {
          console.log("no visible suggestion", {sends,requests,timeline,errors});
          await expect(input).toHaveValue("");
          await shot(page,"prediction-unavailable");
        }
        throw error;
      }
      timeline.push(Date.now()-start);
      await expect(input).toHaveValue("");
      expect(requests).toBe(before+1);
    }
  };
  await send(isolated?"周六想在杭州走走，别排得太满。":single?"我刚开始练硬笔书法，先练哪种笔画比较好？请只推荐一种，简单说说原因。":
    "我周末想坐地铁去杭州西湖拍日出，先推荐一个拍摄地点，其他细节我还没想好。");
  await expect(button(page,"发送")).toBeDisabled();
  const question=await input.getAttribute("placeholder");
  expect(question).toMatch(/[?？]$/);
  await shot(page,"prediction-desktop");
  await input.click();
  await input.press("Enter");
  await expect(input).toHaveValue("");
  const tabFeedback=page.waitForResponse(r=>r.url().endsWith("/feedback") && r.request().postDataJSON()?.event==="accepted");
  await input.press("Tab");
  expect((await tabFeedback).ok()).toBeTruthy();
  await expect(input).toHaveValue(question!);
  timeline.push(Date.now()-start);
  await expect(hint(page)).toHaveCount(0);
  expect(sends).toBe(1);
  if (single) {
    console.log("request, interactive, accepted from browser start (ms)",timeline);
    await input.press("End");
    await input.press("Backspace");
    const suffix=isolated?"，坐地铁方便吗？":"，每天练多久？";
    await input.pressSequentially(suffix);
    await expect(input).toHaveValue(question!.slice(0,-1)+suffix);
    expect([sends,requests]).toEqual([1,1]);
    expect(errors).toEqual([]);
    return;
  }
  const edited=question!.replace(/[?？]$/,"，从龙翔桥出发呢？");
  await send(edited);
  expect(sends).toBe(2);
  await expect(page.locator(".mine .bubble").last()).toContainText(edited);
  for(const width of [320,375,430]){
    await page.setViewportSize({width,height:844});
    const b=page.locator(".suggestion button").first();
    await expect(b).toBeVisible();
    for(const el of [b,button(page,"忽略建议")]){
      const box=await el.boundingBox();
      expect(box && box.height>=44 && box.width>=44 && box.x>=0 && box.x+box.width<=width).toBeTruthy();
    }
    expect(requests).toBe(2);
  }
  await page.evaluate(()=>{ document.documentElement.dir="rtl"; document.documentElement.style.fontSize="22px"; });
  await expect(hint(page)).toHaveAttribute("dir","auto");
  await expect(hint(page)).toBeInViewport({ratio:1});
  await page.evaluate(()=>{ document.documentElement.removeAttribute("dir"); document.documentElement.style.fontSize=""; });
  await page.emulateMedia({colorScheme:"dark"});
  await shot(page,"prediction-mobile");
  const mobile=hint(page);
  const next=await mobile.innerText();
  const touch=await page.context().newCDPSession(page);
  await touch.send("Emulation.setTouchEmulationEnabled",{enabled:true});
  let feedback=false;
  page.on("response",res=>{
    if (res.url().endsWith("/feedback") && res.request().postDataJSON()?.event==="accepted") feedback=res.ok();
  });
  const bounds=await mobile.boundingBox();
  if (!bounds) throw new Error("no touch target");
  const tap=()=>touch.send("Input.dispatchTouchEvent",{type:"touchStart",touchPoints:[
    {x:bounds.x+bounds.width/2,y:bounds.y+bounds.height/2}
  ]}).then(()=>touch.send("Input.dispatchTouchEvent",{type:"touchEnd",touchPoints:[]}));
  await tap();
  await tap();
  await expect(input).toHaveValue(next);
  if (!live) {
    // Exercise the other ordering: the answer has already been inserted
    // and the suggestion has disappeared when the next touch lands.
    await expect(mobile).toHaveCount(0);
    await tap();
    await expect(input).toHaveValue(next);
    await expect(input).toBeFocused();
    await shot(page,"09-draft");
  }
  await expect.poll(()=>feedback).toBe(true);
  await touch.send("Emulation.setTouchEmulationEnabled",{enabled:false});
  await touch.detach();
  await expect(input).toBeFocused();
  expect(sends).toBe(2);
  timeline.push(Date.now()-start);
  console.log("request, interactive, accepted from browser start (ms)",timeline);
  await expect.poll(async()=>page.evaluate(()=>document.querySelectorAll(".suggestion,.accept-tab").length)).toBe(0);
  if (!live) {
    await input.fill("");
    await page.setViewportSize({width:1200,height:800});
    await send("换个地点可以吗");
    await input.press("Shift+Tab");
    await expect(input).not.toBeFocused();
    await input.focus();
    await input.press("Escape");
    await expect(input).toBeFocused();
    await expect(hint(page)).toHaveCount(0);
    await send("现在去哪里");
    await input.dispatchEvent("compositionstart");
    await expect(hint(page)).toHaveCount(0);
    const ime=await input.evaluate(el=>["Tab","Enter"," "].every(key=>
      el.dispatchEvent(new KeyboardEvent("keydown",{key,isComposing:true,bubbles:true,cancelable:true}))));
    expect(ime).toBeTruthy();
    await input.dispatchEvent("compositionend");
    await input.fill("拼音选词");
    await input.fill("");
    await expect(hint(page)).toHaveCount(0);
    await send("鼠标选择");
    await hint(page).click();
    await expect(input).toHaveValue("那下午去哪里比较好？");
    await input.press("Control+z");
    await expect(input).toHaveValue("");
    await send("手机关闭");
    await page.setViewportSize({width:375,height:812});
    await button(page,"忽略建议").click();
    await expect(input).toHaveValue("");
    await expect(input).not.toBeFocused();
    await page.setViewportSize({width:1280,height:800});
    await send("先输入再清空",false);
    await input.fill("临时草稿");
    await input.fill("");
    await page.waitForTimeout(450);
    await expect(hint(page)).toHaveCount(0);
    // 仅延迟这一轮到达服务端的时间，保留受理后 1810 ms 的模型夹具。
    await page.route("**/rooms/*/composer-predictions", async route => {
      await new Promise(resolve => setTimeout(resolve, 450));
      await route.fallback();
    }, { times: 1 });
    await send("临近截止时的回答");
    await page.locator(".timeline").evaluate(el=>{ el.scrollTop=0; });
    await expect(hint(page)).toHaveCount(0);
    await expect(input).toHaveValue("");
    await page.locator(".timeline").evaluate(el=>{ el.scrollTop=el.scrollHeight; });
    await expect(hint(page)).toHaveCount(0);
    await settings(page,false);
    const off=requests;
    await send("关闭建议",false);
    await page.reload();
    await expect(page.locator(".thread-meta")).toHaveText("已连接");
    await button(page,"设置").click();
    await expect(page.getByRole("checkbox",{name:"下一句建议"})).not.toBeChecked();
    await expect(page.getByRole("checkbox",{name:"建议使用统计"})).not.toBeChecked();
    expect(requests).toBe(off);
  }
  expect(errors).toEqual([]);
});
