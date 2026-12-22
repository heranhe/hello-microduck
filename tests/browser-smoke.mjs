// 用真实 Chrome 走一遍实机页面（桌面和手机宽度），机器人是 fake_console.py 里的模拟数据。
// 运行：CHROME=/path/to/chrome node tests/browser-smoke.mjs [截图目录]；需要 Node 22+，无其他依赖。
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {mkdirSync, mkdtempSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const shots = process.argv[2] || path.join(tmpdir(), 'console-shots');
mkdirSync(shots, {recursive: true});
const children = [];
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function until(check, what, ms = 15000) {
  const end = Date.now() + ms;
  for (;;) {
    const value = await Promise.resolve().then(check).catch(() => null);
    if (value) return value;
    if (Date.now() > end) throw new Error(`等不到：${what}`);
    await sleep(100);
  }
}

async function run(name, width, height, port, debugPort) {
  children.push(spawn('python3', [path.join(here, 'fake_console.py'), String(port)], {stdio: 'inherit'}));
  children.push(spawn(process.env.CHROME || 'google-chrome', ['--headless=new', '--no-sandbox', '--use-gl=angle', '--use-angle=swiftshader',
    '--enable-unsafe-swiftshader', `--remote-debugging-port=${debugPort}`, `--user-data-dir=${mkdtempSync(path.join(tmpdir(), 'chrome-'))}`, 'about:blank'], {stdio: 'ignore'}));
  const page = await until(async () => (await (await fetch(`http://127.0.0.1:${debugPort}/json`)).json()).find(item => item.type === 'page'), 'Chrome 启动');
  await until(async () => (await fetch(`http://127.0.0.1:${port}/`)).ok, '中控启动');
  const socket = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise(resolve => { socket.onopen = resolve; });
  let id = 0;
  const waiting = new Map(), problems = [];
  socket.onmessage = event => {
    const message = JSON.parse(event.data);
    if (message.id) { waiting.get(message.id)(message); return; }
    if (message.method === 'Runtime.exceptionThrown') problems.push(message.params.exceptionDetails.exception?.description || message.params.exceptionDetails.text);
    if (message.method === 'Log.entryAdded' && message.params.entry.level === 'error' && !/favicon|409/.test(message.params.entry.url + message.params.entry.text)) problems.push(message.params.entry.text);
  };
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    waiting.set(++id, message => message.error ? reject(new Error(message.error.message)) : resolve(message.result));
    socket.send(JSON.stringify({id, method, params}));
  });
  const js = async expression => {
    const {result, exceptionDetails} = await send('Runtime.evaluate', {expression, awaitPromise: true, returnByValue: true});
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description || exceptionDetails.text);
    return result.value;
  };
  const shot = async label => writeFileSync(path.join(shots, `${name}-${label}.png`), Buffer.from((await send('Page.captureScreenshot')).data, 'base64'));
  // 真实鼠标点击：被别的元素挡住就会失败
  const click = async selector => {
    const point = await js(`(() => { const e = document.querySelector(${JSON.stringify(selector)}); e.scrollIntoView({block: 'center'}); const r = e.getBoundingClientRect();
      const x = r.x + r.width / 2, y = r.y + r.height / 2, top = document.elementFromPoint(x, y); return {x, y, disabled: e.disabled === true, hit: e.contains(top), top: top?.outerHTML.slice(0, 120)}; })()`);
    assert.ok(!point.disabled, `${name}: ${selector} 还是禁用状态`);
    assert.ok(point.hit, `${name}: ${selector} 被挡住：${point.top}`);
    for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', {type, x: point.x, y: point.y, button: 'left', clickCount: 1});
  };
  const layout = async label => {
    const box = await js(`(() => { const r = document.getElementById('live-relax').getBoundingClientRect(); return {overflow: document.documentElement.scrollWidth - innerWidth, top: r.top, bottom: r.bottom, left: r.left, right: r.right, w: innerWidth, h: innerHeight}; })()`);
    assert.ok(box.overflow <= 0, `${name}/${label}: 横向溢出 ${box.overflow}px`);
    assert.ok(box.bottom > box.top && box.top >= 0 && box.bottom <= box.h && box.left >= 0 && box.right <= box.w, `${name}/${label}: 卸力按钮不在屏幕内`);
    // 桌面上急停条不能压到右侧面板；两种宽度下，面板滚到底最后一个按钮都要点得到
    const clear = await js(`(() => { const bar = document.getElementById('estop-bar').getBoundingClientRect(), panel = document.getElementById('panel');
      const last = [...panel.querySelectorAll('button:not([hidden])')].filter(b => b.offsetParent).at(-1); last.scrollIntoView({block: 'end'});
      if (innerWidth < 821) scrollTo(0, document.documentElement.scrollHeight);
      const r = last.getBoundingClientRect(), side = innerWidth < 821 || bar.right <= panel.getBoundingClientRect().left;
      const hit = last.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)); scrollTo(0, 0); panel.scrollTop = 0; return {side, hit, last: last.textContent}; })()`);
    assert.ok(clear.side && clear.hit, `${name}/${label}: 急停条挡住了面板 ${JSON.stringify(clear)}`);
    await shot(label);
  };

  await send('Runtime.enable'); await send('Log.enable'); await send('Page.enable');
  await send('Emulation.setDeviceMetricsOverride', {width, height, deviceScaleFactor: 1, mobile: width < 600});
  await send('Page.navigate', {url: `http://127.0.0.1:${port}/`});
  await until(() => js(`!document.querySelector('[data-live-connect]').disabled`), '登录表单可用');
  assert.equal(await js(`document.getElementById('live-password').value`), '');
  assert.ok(await js('document.documentElement.scrollWidth <= innerWidth'), `${name}: 登录页横向溢出`);
  await shot('1-login');
  await js(`document.getElementById('live-target').value = 'radxa@duck.local'`);
  await click('[data-live-connect]');
  await until(() => js(`dlg.open && dlg.textContent.includes('SHA256:fixture')`), '指纹弹窗');
  await shot('2-fingerprint');
  await click('#confirmLive');
  await until(() => js(`live.step === 'check' && liveFresh()`), '连接成功');
  await sleep(1500);
  await layout('3-check');
  await js(`liveStep('pose')`);
  await click('#stage-mode-commissioning');
  await until(() => js('dlg.open'), '切换弹窗');
  assert.ok(await js(`Boolean(dlg.querySelector('.estop.inline'))`), '弹窗里没有卸力按钮');
  await shot('4-switch-dialog');
  await click('#confirmLive');
  await until(() => js('liveMotorReady()'), '标定模式就绪');
  await layout('5-pose');
  await js(`liveSelect('left_knee')`);
  await click('[data-a="liveMeasure"]');
  await sleep(300);
  await layout('6-measure');
  await until(() => js(`live.directions.get('left_knee') === -1`), '测出方向');
  await sleep(500);
  await layout('7-measured');
  await click('[data-a="liveBackups"]');
  await until(() => js('dlg.open'), '备份弹窗');
  await click('.estop.inline');
  assert.equal(await js('dlg.open'), false);
  await until(() => js(`live.relaxState?.kind === 'ok'`), '弹窗里卸力得到确认');
  await js(`live.relaxState = null; liveRelaxUpdate()`);
  await click('#live-relax');
  await until(() => js(`live.relaxState?.kind === 'ok'`), '急停按钮得到确认');
  await layout('8-relaxed');
  await js(`live.relaxState = null; liveRelaxUpdate()`);
  await send('Input.dispatchKeyEvent', {type: 'keyDown', modifiers: 1, code: 'KeyX', key: 'x', windowsVirtualKeyCode: 88});
  await until(() => js(`live.relaxState?.kind === 'ok'`), 'Alt+X 得到确认');
  await click('#mode-toggle');
  // 慢机器上反馈可能刚好过期，这时会先问一次再断开，两种都算正常
  await until(async () => {
    if (await js('dlg.open')) await click('#confirmLive');
    return js('!live.mode');
  }, '进入演示').catch(async error => {
    error.message += ' ' + await js(`JSON.stringify({open: dlg.open, dialog: dlg.textContent.slice(0, 80), busy: live.busy, relaxing: live.relaxing, connected: liveConnected(), error: live.error, notice: live.notice, feedback: live.feedbackError, y: scrollY})`);
    throw error;
  });
  assert.equal(await js('liveConnected()'), false);
  assert.equal(await js(`document.getElementById('live-relax').hidden`), true);
  await shot('9-demo');
  assert.deepEqual(problems, []);
  socket.close();
  console.log(`${name} ${width}×${height} 通过`);
}

let failed = false;
try {
  await Promise.all([run('desktop', 1280, 800, 18101, 19101), run('phone', 390, 844, 18102, 19102)]);
} catch (error) {
  failed = true;
  console.error(error);
} finally {
  for (const child of children) child.kill();
}
process.exit(failed ? 1 : 0);
