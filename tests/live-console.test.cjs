const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../backend/static/live.js'), 'utf8');
function fixture({calibrationResponse, statusResponse, sessionResponse} = {}) {
  const requests = [];
  let connected = false;
  let saved = [];
  let now = 1000;
  let tick, interval;
  const joint = {id: 20, key: 'left_hip_yaw'};
  const report = () => connected ? {
    connected, target: 'radxa@fixture.local',
    bus: {mode:'commissioning', torque_state:'off', updated_at_us:now * 1000,
      last_sample:{at_us:now * 1000 - 50, servos:[{id:20, joint:joint.key, position_raw:2050}]}},
  } : {connected};
  const context = vm.createContext({
    K: Math.PI * 2 / 4096, J: [joint], reduced:false, render(){}, $(){return null}, AbortSignal,
    performance:{now:() => now}, setInterval(callback, ms){tick = callback; interval = ms},
    isBusy(){return false}, tuneDirty(){return false}, S:{pad:{sub:'ready'}},
    fetch: async (route, options) => {
      const body = options.body && JSON.parse(options.body);
      requests.push({route, body, token:options.headers?.['X-Session-Token']});
      if (route === '/api/command') {
        assert.equal(body.action, 'capture');
        saved = [{id:20, calibrated:true, zero_raw:2050, direction:1}];
        return {ok:true, json:async () => ({result:{saved:true}})};
      }
      if (route === '/api/connect') connected = true;
      if (route === '/api/calibration') {
        if (calibrationResponse) await calibrationResponse;
        return {ok:true, json:async () => ({result:{calibration:{joints:saved}}})};
      }
      if (route === '/api/session') return sessionResponse?.() || {ok:true, json:async () => ({mode:'real', token:'test-session-ticket'})};
      if (route === '/api/status') {
        const response = statusResponse?.();
        if (response) return response;
      }
      return {ok:true, json:async () => ({result:report()})};
    },
    localStorage: {getItem(){return 'local-fixture-example'}, setItem(){}},
    FormData: class {get(key) {return ({target:'radxa@fixture.local',port:'22',socket:'/run/robotd.sock',password:'local-fixture-example'})[key]}},
  });
  vm.runInContext(source, context);
  const run = input => vm.runInContext(input, context);
  run('globalThis.updatePanel = liveUpdate');
  run('liveUpdate = () => { live.feedbackVisible = liveFresh(); }');
  return {run, requests, advance(ms){now += ms}, tick(){tick()}, interval:() => interval};
}

test('connection status and the header action follow login, feedback loss and confirmed disconnect', async () => {
  let response;
  const {run, requests, advance, tick} = fixture({statusResponse: () => response});
  run(`
    globalThis.nodes = Object.fromEntries(['live-message', 'link', 'link-state', 'link-detail', 'live-relax', 'mode-toggle',
      'live-connection-action', 'live-password'].map(id => [id, {classList:{toggle(){}}}]));
    nodes['live-target'] = {value:live.target};
    nodes['live-password'].focus = () => { nodes['live-password'].focused = true; };
    $ = id => nodes[id];
    globalThis.document = {querySelectorAll: () => []};
    globalThis.R = null;
    globalThis.aboutNote = '';
    globalThis.html = String.raw;
    liveUpdate = updatePanel;
    render = () => { globalThis.panelMarkup = liveConnectionPanel(); liveUpdate(); };
    render();
  `);
  assert.equal(run(`nodes['live-connection-action'].textContent`), '登录');
  await run('liveStart()');
  await run('liveConnect({elements:{password:{value:"local-fixture-example"}}})');
  await run('Promise.all([live.pendingRead, live.pendingCalibration])');
  run(`nodes['live-count'] = {}; liveUpdate()`);
  assert.match(run(`nodes['live-count'].textContent`), /1 \/ 1 颗有实时反馈/);
  advance(501);
  run('liveUpdate()');
  assert.match(run(`nodes['live-count'].textContent`), /实时读数暂不可用/);
  run(`liveStep('connect')`);
  assert.match(run('panelMarkup'), /已连接机器人/);
  assert.equal(run(`nodes['live-connection-action'].textContent`), '断开');

  response = {ok:false, json:async () => ({error:'反馈通道暂不可用'})};
  await run('liveRefresh()');
  assert.doesNotMatch(run('panelMarkup'), /已连接机器人/);
  assert.equal(run(`nodes['link-state'].textContent`), '等待机器人响应');

  response = {ok:true, json:async () => ({result:{connected:false, reason:'SSH 已断开。'}})};
  advance(1000);
  tick();
  await run('live.pendingRead');
  assert.equal(run('liveConnected()'), false);
  assert.match(run('panelMarkup'), /连接 MicroDuck/);
  assert.equal(run(`nodes['link-state'].textContent`), 'SSH 已断开');
  assert.equal(run(`nodes['live-connection-action'].textContent`), '重连');
  assert.equal(run(`nodes['live-relax'].hidden`), true);
  run(`liveHandleClick({dataset:{a:'liveConnectionAction'}})`);
  assert.equal(run(`nodes['live-password'].focused`), true);
  assert.equal(requests.filter(request => request.route === '/api/connect').length, 1);
});

test('starting the local session can be retried after a network failure', async () => {
  let attempts = 0;
  const {run, interval, requests} = fixture({sessionResponse: () => {
    if (++attempts === 1) throw new TypeError('Failed to fetch');
  }});
  await run('liveStart()');
  assert.equal(run('live.sessionFailed'), true);
  assert.equal(run('live.token'), '');
  await run('Promise.all([liveStart(), liveStart()])');
  assert.equal(run('live.sessionFailed'), false);
  assert.ok(run('live.token'));
  assert.equal(interval(), 100);
  assert.deepEqual(requests.map(request => request.route), ['/api/session', '/api/session', '/api/status']);
});

test('default mode submits SSH credentials only to the local connect API and reads real joint feedback', async () => {
  const {run, requests} = fixture();
  assert.equal(run('live.mode'), true);
  await run('liveStart()');
  await run('liveConnect({elements:{password:{value:"local-fixture-example"}}})');
  await run('live.pendingRead');
  assert.equal(run('live.step'), 'check');
  assert.equal(run('liveServo(J[0]).position_raw'), 2050);
  assert.deepEqual(requests.find(request => request.route === '/api/connect'), {
    route:'/api/connect', token:'test-session-ticket', body:{target:'radxa@fixture.local', port:22, socket:'/run/robotd.sock', password:'local-fixture-example'},
  });
  assert.equal(run('Object.hasOwn(live, "password")'), false);
});

test('real capture is blocked on stale feedback and reads back the saved joint after an accepted write', async () => {
  const {run, requests} = fixture();
  await run('liveStart()');
  await run('liveConnect({elements:{password:{value:"local-fixture-example"}}})');
  await run('Promise.all([live.pendingRead, live.pendingCalibration])');
  const payload = `{action:'capture', id:20, supported:true, angle_deg:0, direction:1, min_deg:-17, max_deg:17}`;
  await run(`live.receivedAt=0; liveOperate(${payload}, '已保存')`);
  assert.equal(requests.filter(request => request.route === '/api/command').length, 0);
  await run(`liveRefresh();`);
  await run(`liveOperate(${payload}, '已保存')`);
  assert.deepEqual(requests.slice(-3).map(request => request.route), ['/api/command', '/api/status', '/api/calibration']);
  assert.equal(run('liveSaved(J[0]).zero_raw'), 2050);
});

test('100 ms feedback polling continues while calibration is pending', async () => {
  let finishCalibration;
  const calibrationResponse = new Promise(resolve => {finishCalibration = resolve;});
  const {run, requests, tick, advance, interval} = fixture({calibrationResponse});
  await run('liveStart()');
  await run('liveConnect({elements:{password:{value:"local-fixture-example"}}})');
  await run('live.pendingRead');
  assert.equal(interval(), 100);
  for (let i = 0; i < 10; i++) {
    advance(100);
    tick();
    tick();
    await run('live.pendingRead');
  }
  assert.equal(requests.filter(request => request.route === '/api/status').length, 12);
  assert.equal(requests.filter(request => request.route === '/api/calibration').length, 1);
  assert.equal(run('liveServo(J[0]).position_raw'), 2050);
  finishCalibration();
  await run('live.pendingCalibration');
});

test('the model settles within 65 ms and holds the last pose when feedback expires', () => {
  const {run, advance} = fixture();
  run(`globalThis.motion = position => ({connected:true, bus:{mode:'motion', phase:'control', native:{
    sample_age_ms:20, joints:[{id:20, name:J[0].key, position_raw:2013, position_rad:position}]
  }}});
  liveModelPose(performance.now())`);
  run('liveAccept(motion(1))');
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 0);
  advance(32.5);
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 0.5);
  advance(32.5);
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 1);
  advance(416);
  assert.equal(run('liveFresh()'), false);
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 1);
  run('liveAccept(motion(2), performance.now() - 600)');
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 1);
  run('liveAccept({connected:false})');
  assert.equal(run('liveModelPose(performance.now())[J[0].key]'), 0);
});

test('demo switch stays in the same UI, resets unsubmitted password and performs no SSH calls', () => {
  const {run, requests} = fixture();
  run(`globalThis.input = {value:'unsubmitted-test-value'}; $ = id => id === 'live-password' ? input : null; live.remember = false; liveToggle()`);
  assert.equal(run('live.mode'), false);
  assert.equal(run('input.value'), '');
  run('liveToggle()');
  assert.equal(run('live.mode'), true);
  assert.deepEqual(requests, []);
});

test('motion mode reads native joint positions without a commissioning last_sample', () => {
  const {run} = fixture();
  run(`liveAccept({connected:true, bus:{mode:'motion', phase:'control', fresh_sample:true, native:{
    sample_age_ms:20, torque_state_confirmed:true, joints:[
      {id:20, name:J[0].key, position_raw:2013, position_rad:0.125, volts:7.3, temperature_c:29, feedback_fresh:true, sample_age_ms:20}
    ]
  }}})`);
  assert.equal(run('liveServo(J[0]).position_raw'), 2013);
  assert.equal(run('liveServo(J[0]).volts'), 7.3);
  assert.equal(run('livePose()[J[0].key]'), 0.125);
  assert.equal(run('liveTorqueLabel()'), '已上力');
  assert.equal(run('liveMotorReady()'), false);

  run('live.report.bus.native.joints[0].feedback_fresh = false');
  assert.equal(run('liveServo(J[0])'), null);
  run('live.report.bus.native.joints[0].feedback_fresh = true; live.report.bus.native.joints[0].sample_age_ms = 501');
  assert.equal(run('liveServo(J[0])'), null);
  run('live.report.bus.native.joints[0].sample_age_ms = 20; live.report.bus.fresh_sample = false');
  assert.equal(run('liveServo(J[0])'), null);
  run('live.report.bus.fresh_sample = true; live.report.bus.native.sample_age_ms = null');
  assert.equal(run('liveServo(J[0])'), null);
});

test('liveSwitchMode calls /api/switch-mode and transitions to commissioning', async () => {
  const requests = [];
  let mode = 'motion';
  let now = 1000;
  const joint = {id: 20, key: 'left_hip_yaw', zone: 'left', dir: 1, lo: -25, hi: 30};
  const context = vm.createContext({
    K: Math.PI * 2 / 4096, J: [joint], reduced: false, render(){}, $(){return null}, AbortSignal,
    performance: {now: () => now}, setInterval(){},
    isBusy(){return false}, tuneDirty(){return false}, S: {pad: {sub: 'ready'}},
    fetch: async (route, options) => {
      const body = options.body && JSON.parse(options.body);
      requests.push({route, body});
      if (route === '/api/session') return {ok:true, json:async () => ({mode:'real', token:'t'})};
      if (route === '/api/switch-mode') {
        mode = body.target;
        return {ok:true, json:async () => ({result:{switched:true, already:false, torque_off:true, mode, bus:{mode, torque_state:'off', updated_at_us:1000, last_sample:{at_us:990, servos:[{id:20, joint:joint.key, position_raw:2048}]}}}})};
      }
      if (route === '/api/calibration') return {ok:true, json:async () => ({result:{calibration:{joints:[]}}})};
      return {ok:true, json:async () => ({result:{
        connected: true, target: 'radxa@fixture.local',
        bus: {mode, torque_state: mode === 'commissioning' ? 'off' : undefined, updated_at_us: 1000,
          last_sample: {at_us: 990, servos: [{id: 20, joint: joint.key, position_raw: 2048}]}},
      }})};
    },
    localStorage: {getItem(){return 'local-fixture-example'}, setItem(){}},
  });
  vm.runInContext(source, context);
  const run = input => vm.runInContext(input, context);
  run('liveUpdate = () => {}');
  await run('liveStart()');
  await run(`liveSwitchMode('commissioning')`);
  assert.equal(run('live.report.bus.mode'), 'commissioning');
  assert.equal(run('live.error'), '');
  assert.deepEqual(requests.find(r => r.route === '/api/switch-mode').body, {target:'commissioning', supported:true});
});

test('liveCapturePayload preserves saved direction and limits and liveCheckCaptureWindow validates boundaries', () => {
  const {run} = fixture();
  run(`
    globalThis.HOME = {left_ankle: 25.95, head_yaw: 0};
    globalThis.mouth = {id: 34, key: 'mouth', zone: 'head', dir: 1, lo: -5, hi: 30};
    globalThis.ankle = {id: 24, key: 'left_ankle', zone: 'left', dir: 1, lo: -90, hi: 90};
    globalThis.headYaw = {id: 32, key: 'head_yaw', zone: 'head', dir: 1, lo: -170, hi: 170};
    live.calibration = {calibration: {joints: [
      {id: 24, calibrated: true, zero_raw: 2163, direction: -1, min_rad: -70 * Math.PI / 180, max_rad: 70 * Math.PI / 180},
    ]}};
  `);
  assert.deepStrictEqual(JSON.parse(JSON.stringify(run('liveCapturePayload(ankle)'))), {
    action: 'capture', id: 24, supported: true, angle_deg: 0, direction: -1, direction_measured: true, min_deg: -70, max_deg: 70,
  });
  assert.deepStrictEqual(JSON.parse(JSON.stringify(run('liveCapturePayload(mouth)'))), {
    action: 'capture', id: 34, supported: true, angle_deg: 0, direction: null, direction_measured: false, min_deg: -5, max_deg: 30,
  });
  assert.equal(run('liveCheckCaptureWindow(ankle, -10, {angle_deg:0, direction:-1, min_deg:-70, max_deg:70}).ok'), false);
  assert.equal(run('liveCheckCaptureWindow(ankle, 200, {angle_deg:0, direction:-1, min_deg:-70, max_deg:70}).ok'), false);
  assert.equal(run('liveCheckCaptureWindow(ankle, 2048, {angle_deg:0, direction:-1, min_deg:-20, max_deg:20}).ok'), false);
  assert.equal(run('liveCheckCaptureWindow(headYaw, 1950, {angle_deg:0, direction:-1, min_deg:-170, max_deg:170}).level'), 'warn');
  assert.equal(run('liveCheckCaptureWindow(ankle, 2163, {angle_deg:0, direction:-1, min_deg:-70, max_deg:70}).level'), 'ok');
});

test('single-joint and batch calibration require explicit pose confirmation naming the exact servo or 5-servo group', async () => {
  const confirms = [];
  let now = 1000;
  const joints = [
    {id: 20, key: 'left_hip_yaw', label: '左髋转向', zone: 'left', dir: -1, lo: -25, hi: 30},
    {id: 21, key: 'left_hip_roll', label: '左髋侧摆', zone: 'left', dir: -1, lo: -22, hi: 22},
    {id: 22, key: 'left_hip_pitch', label: '左髋前后', zone: 'left', dir: -1, lo: -90, hi: 90},
    {id: 23, key: 'left_knee', label: '左膝', zone: 'left', dir: -1, lo: -90, hi: 90},
    {id: 24, key: 'left_ankle', label: '左踝', zone: 'left', dir: -1, lo: -70, hi: 70},
  ];
  const BY = Object.fromEntries(joints.map(j => [j.key, j]));
  const context = vm.createContext({
    K: Math.PI * 2 / 4096, J: joints, BY, ZONES: [{k:'left', label:'左腿'}],
    SHORT: {left_hip_yaw:'转向', left_hip_roll:'侧摆', left_hip_pitch:'前后', left_knee:'膝', left_ankle:'踝'},
    inZone: z => joints.filter(j => j.zone === z),
    HOME: {left_ankle: 25.95},
    html: String.raw,
    dlg: {showModal(){}, close(){}},
    mount(){},
    reduced: false, render(){}, $(){return null}, AbortSignal,
    performance: {now: () => now}, setInterval(){},
    isBusy(){return false}, tuneDirty(){return false}, S: {pad: {sub: 'ready'}},
    fetch: async (route) => {
      if (route === '/api/session') return {ok:true, json:async () => ({mode:'real', token:'t'})};
      if (route === '/api/calibration') return {ok:true, json:async () => ({result:{calibration:{joints:joints.map(j => ({id:j.id, calibrated:true, zero_raw:2048, direction:-1, min_rad:j.lo*Math.PI/180, max_rad:j.hi*Math.PI/180}))}}})};
      return {ok:true, json:async () => ({result:{
        connected: true, target: 'radxa@fixture.local',
        bus: {mode:'commissioning', phase:'ready', torque_state:'off', updated_at_us:1000,
          last_sample:{at_us:980, servos:joints.map(j => ({id:j.id, joint:j.key, position_raw:2048}))}},
      }})};
    },
  });
  vm.runInContext(source, context);
  const run = input => vm.runInContext(input, context);
  run('liveUpdate = () => {}');
  run('liveConfirm = (title, details, label) => { globalThis._confirms.push({title, details, label}); }');
  context._confirms = confirms;
  await run('liveStart()');
  await run('liveRefreshCalibration()');
  run('live.step = "pose"; live.selected = "left_ankle";');
  const panelHtml = run('liveCapturePanel()');
  assert.doesNotMatch(panelHtml, /确认全部卸力/);
  run(`liveHandleSubmit({preventDefault(){}, target:{id:'live-capture', elements:{direction:{value:'-1'}, angle:{value:'0'}, min:{value:'-70'}, max:{value:'70'}}}})`);
  assert.equal(confirms.length, 1);
  assert.match(confirms[0].title, /24 号（左踝）/);
  assert.match(confirms[0].details, /与左侧图中的舵机摆放角度完全一致/);
  run(`liveHandleClick({dataset:{a:'liveCaptureGroup', group:'left'}})`);
  assert.equal(confirms.length, 2);
  assert.match(confirms[1].title, /左腿 5 个舵机/);
  assert.match(confirms[1].details, /左腿 5 个舵机（20 转向、21 侧摆、22 前后、23 膝、24 踝）/);
  assert.match(confirms[1].details, /与左侧图中的舵机摆放角度完全一致/);
});

test('commissioning livePose reports true zero without HOME offset and liveModelImuQuat tracks gravity tilt', () => {
  const {run, advance} = fixture();
  run(`
    globalThis.HOME = {left_hip_yaw: 25.95};
    live.calibration = {calibration: {joints: [{id: 20, calibrated: true, zero_raw: 2050, direction: -1}]}};
    liveAccept({
      connected: true,
      bus: {
        mode: 'commissioning', phase: 'ready', torque_state: 'off', updated_at_us: 1000,
        last_sample: {
          at_us: 960,
          servos: [{id: 20, joint: J[0].key, position_raw: 2050}],
          imu: {ready: true, valid: true, gravity: [-1, 0, 0]},
        },
      },
    });
  `);
  assert.equal(run('livePose()[J[0].key]'), 0);
  const qBack = JSON.parse(JSON.stringify(run('liveModelImuQuat(performance.now())')));
  assert.ok(Math.abs(qBack[0] - Math.SQRT1_2) < 1e-6);
  assert.ok(Math.abs(qBack[1]) < 1e-6);
  assert.ok(Math.abs(qBack[2] + Math.SQRT1_2) < 1e-6);
  assert.ok(Math.abs(qBack[3]) < 1e-6);
  const qUp = JSON.parse(JSON.stringify(run('liveGravityQuaternion([0, 0, -1])')));
  assert.deepEqual(qUp, [1, 0, 0, 0]);
  advance(600);
  assert.equal(run('liveFresh()'), false);
  assert.deepEqual(JSON.parse(JSON.stringify(run('liveModelImuQuat(performance.now())'))), qBack);
  // Switching to motion mode without IMU must clear stale commissioning tilt instead of hovering sideways.
  run(`liveAccept({connected: true, bus: {mode: 'motion', phase: 'control', fresh_sample: true, native: {sample_age_ms: 10, joints: []}}})`);
  assert.equal(run('liveModelImuQuat(performance.now())'), null);
  // Motion mode with live bus.imu.gravity updates immediately.
  run(`liveAccept({connected: true, bus: {mode: 'motion', phase: 'control', fresh_sample: true, imu: {ready: true, valid: true, gravity: [0, 0, -1]}, native: {sample_age_ms: 10, joints: []}}})`);
  assert.deepEqual(JSON.parse(JSON.stringify(run('liveModelImuQuat(performance.now())'))), [1, 0, 0, 0]);
  run('liveAccept({connected: false})');
  assert.equal(run('liveModelImuQuat(performance.now())'), null);
});

test('stage top-right mode shortcut reflects commissioning/motion state and hides when disconnected', () => {
  const {run} = fixture();
  run(`
    const mkBtn = () => ({
      disabled: false,
      attrs: {},
      classes: new Set(),
      classList: { toggle(name, on) { if (on) this._s.add(name); else this._s.delete(name); } },
      setAttribute(k, v) { this.attrs[k] = v; },
    });
    const comm = mkBtn(); comm.classList._s = comm.classes;
    const mot = mkBtn(); mot.classList._s = mot.classes;
    const sw = {hidden: true};
    globalThis.nodes = {
      'live-message': {}, link: {classList:{toggle(){}}}, 'link-state': {}, 'link-detail': {},
      'live-relax': {}, 'mode-toggle': {}, 'live-connection-action': {},
      stageModeSwitch: sw, 'stage-mode-commissioning': comm, 'stage-mode-motion': mot,
    };
    $ = id => nodes[id] || null;
    globalThis.document = {querySelectorAll: () => []};
    globalThis.R = null;
    liveUpdate = updatePanel;
    liveAccept({connected: true, target: 'radxa@fixture.local', bus: {mode: 'commissioning', torque_state: 'off', updated_at_us: 1000, last_sample: {at_us: 960, servos: [{id: 20, joint: J[0].key, position_raw: 2050}]}}});
    liveUpdate();
  `);
  assert.equal(run('nodes.stageModeSwitch.hidden'), false);
  assert.equal(run('nodes["stage-mode-commissioning"].classes.has("active")'), true);
  assert.equal(run('nodes["stage-mode-commissioning"].disabled'), true);
  assert.equal(run('nodes["stage-mode-motion"].disabled'), false);
  run(`live.report.bus.mode = 'motion'; liveUpdate();`);
  assert.equal(run('nodes["stage-mode-motion"].classes.has("active-motion")'), true);
  assert.equal(run('nodes["stage-mode-motion"].disabled'), true);
  assert.equal(run('nodes["stage-mode-commissioning"].disabled'), false);
  run(`liveAccept({connected: false}); liveUpdate();`);
  assert.equal(run('nodes.stageModeSwitch.hidden'), true);
});

// ───── 审查修复的回归测试 ─────
// 按页面真实顺序加载：先 live.js，再执行 calibration.html 里的关节表（J、HOME 都是 const）
const page = fs.readFileSync(path.join(__dirname, '../tool/calibration.html'), 'utf8');
const tables = page.slice(page.indexOf('const J=['), page.indexOf('const CALIBRATION_ZERO_POSE'));
function robot({respond = {}, status, calibration = []} = {}) {
  const requests = [], store = {}, nodes = {};
  let now = 1000, tick;
  const node = id => nodes[id] ??= {hidden: true, classList: {toggle(){}, remove(){}}, setAttribute(){}, textContent: ''};
  const context = vm.createContext({
    reduced: false, html: String.raw, AbortSignal, URL, Blob, document: {querySelectorAll: () => []},
    performance: {now: () => now}, setInterval(callback){tick = callback}, render(){},
    isBusy: () => false, tuneDirty: () => false, S: {pad: {}},
    localStorage: {getItem: key => store[key] ?? null, setItem: (key, value) => {store[key] = value}, removeItem: key => {delete store[key]}},
    fetch: async (route, options = {}) => {
      const name = route.slice(5), body = options.body && JSON.parse(options.body);
      requests.push({name, body, token: options.headers?.['X-Session-Token']});
      const custom = respond[name]?.(body, options.headers);
      if (custom instanceof Error) throw custom;
      if (custom?.error) return {ok: false, status: custom.status || 502, json: async () => custom};
      const base = {
        session: {mode: 'real', token: 't'},
        calibration: {calibration: {joints: calibration}},
        status: status ? status(now) : {connected: false},
      }[name];
      const value = custom ?? base ?? {};
      return {ok: true, status: 200, json: async () => name === 'session' ? value : {result: value}};
    },
  });
  context.$ = id => ['live-message', 'live-relax', 'live-relax-status'].includes(id) ? node(id) : null;
  vm.runInContext(source, context);
  vm.runInContext(tables, context);
  const run = input => vm.runInContext(input, context);
  run('liveUpdate = () => { live.feedbackVisible = liveFresh(); liveRelaxUpdate(); }');
  return {run, requests, store, nodes, advance(ms){now += ms}, tick: () => tick(),
    count: name => requests.filter(request => request.name === name).length};
}
const IDS = {20:'left_hip_yaw',21:'left_hip_roll',22:'left_hip_pitch',23:'left_knee',24:'left_ankle',10:'right_hip_yaw',11:'right_hip_roll',12:'right_hip_pitch',13:'right_knee',14:'right_ankle',30:'neck_pitch',31:'head_pitch',32:'head_yaw',33:'head_roll',34:'mouth'};
const commissioning = (now, raws = {}) => ({connected: true, target: 'radxa@duck', bus: {mode: 'commissioning', phase: 'ready', torque_state: 'off',
  updated_at_us: now * 1000, last_sample: {at_us: now * 1000 - 50, servos: Object.entries(IDS).map(([id, joint]) => ({id: Number(id), joint, position_raw: raws[id] ?? 2048}))}}});
const motion = (now, powered = true) => ({connected: true, target: 'radxa@duck', bus: {mode: 'motion', phase: 'control', cycle: now,
  native: {sample_age_ms: 5, torque_state_confirmed: powered, joints: []}}});
// 固件给未标定关节的占位值
const blank = Object.entries(IDS).map(([id, name]) => ({id: Number(id), name, zero_raw: 2048, direction: 1, calibrated: false, min_rad: null, max_rad: null}));

test('B1: 固件只说收到请求时不能显示已卸力，确认后才显示', async () => {
  let confirmed = false;
  const {run, nodes, requests, advance} = robot({status: now => motion(now, !confirmed), respond: {command: () => ({requested: true, confirmed})}});
  await run('liveStart()');
  await run('liveRelax()');
  assert.deepEqual(requests.find(request => request.name === 'command').body, {action: 'relax'});
  assert.match(nodes['live-relax-status'].className, /bad/);
  assert.match(nodes['live-relax-status'].textContent, /没有确认卸力/);
  confirmed = true;
  advance(100);
  await run('liveRelax()');
  assert.match(nodes['live-relax-status'].className, /ok/);
  // 之后又上力，旧的“已确认”要消失
  confirmed = false; advance(100);
  await run('liveRefresh()'); run('liveUpdate()');
  assert.equal(nodes['live-relax-status'].hidden, true);
});

test('D1: 卸力一次点击就发出，忙碌、连按和掉线后都能用', async () => {
  const {run, count, nodes} = robot({status: motion, respond: {command: () => ({confirmed: false})}});
  await run('liveStart()');
  run('live.busy = true; liveUpdate()');
  assert.equal(nodes['live-relax'].hidden, false);
  const first = run(`liveHandleClick({dataset: {a: 'liveRelax'}}); liveRelax()`);
  assert.equal(count('command'), 2);
  await first;
  run('live.busy = false; liveAccept({connected: false, can_reconnect: true, reason: "断开"}); liveUpdate()');
  assert.equal(nodes['live-relax'].hidden, false);
  await run('liveRelax()');
  assert.equal(count('command'), 3);
});

test('B3: 未标定关节不沿用固件占位方向，测出方向后才能批量写入', async () => {
  const raws = {};
  const {run, count, requests, advance} = robot({calibration: blank, status: now => commissioning(now, raws),
    respond: {'command-batch': body => ({saved: true, count: body.joints.length})}});
  await run('liveStart()');
  await run('liveRefreshCalibration()');
  await run(`liveCaptureGroup(J, '全身', {skipConfirm: true})`);
  assert.equal(count('command-batch'), 0);
  assert.match(run('live.error'), /15 颗没测过方向/);
  assert.equal(run(`liveCheckCaptureWindow(BY.left_knee, 2048, liveCapturePayload(BY.left_knee)).ok`), false);
  // 膝盖往箭头方向掰，读数减少，方向应为 −1
  run('liveMeasureStart(BY.left_knee)');
  raws[23] = 2048 - 60; advance(100); await run('liveRefresh()');
  assert.equal(run('live.measure.key'), 'left_knee');
  raws[23] = 2048 - 200; advance(100); await run('liveRefresh()');
  assert.equal(run('live.measure'), null);
  assert.equal(run('liveCapturePayload(BY.left_knee).direction'), -1);
  // 跨过 0/4095 边界也按短弧判断
  raws[24] = 4050; advance(100); await run('liveRefresh()');
  run('liveMeasureStart(BY.left_ankle)');
  raws[24] = 150; advance(100); await run('liveRefresh()');
  assert.equal(run(`live.directions.get('left_ankle')`), 1);
  raws[23] = raws[24] = 2048; advance(100); await run('liveRefresh()');
  await run(`liveCaptureGroup([BY.left_knee], '左膝', {skipConfirm: true})`);
  assert.deepEqual(requests.find(request => request.name === 'command-batch').body.joints.map(item => [item.id, item.direction, item.direction_measured]), [[23, -1, true]]);
});

test('B3: 掰错关节时不记录方向', async () => {
  const raws = {};
  const {run, advance} = robot({calibration: blank, status: now => commissioning(now, raws)});
  await run('liveStart()');
  run('liveMeasureStart(BY.left_knee)');
  raws[13] = 2400; advance(100); await run('liveRefresh()');
  assert.equal(run('live.measure.other.id'), 13);
  assert.equal(run('live.directions.size'), 0);
});

test('B4: 进入演示会先断开实机，扭矩未确认时先询问', async () => {
  let powered = true;
  const {run, count} = robot({status: now => motion(now, powered), respond: {disconnect: () => ({connected: false})}});
  run('globalThis.asked = 0; liveDialog = () => { asked++; }; $ = () => ({})');
  await run('liveStart()');
  run('$ = id => id === "confirmLive" ? (globalThis.button ??= {}) : null; liveToggle()');
  assert.equal(run('asked'), 1);
  assert.equal(run('live.mode'), true);
  assert.equal(count('disconnect'), 0);
  run('globalThis.dlg = {close(){}}; button.onclick()');
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(count('disconnect'), 1);
  assert.equal(run('live.mode'), false);
});

test('B5: 没有确认扭矩时，切换结果不说已卸力', async () => {
  const {run} = robot({status: motion, respond: {'switch-mode': () => ({switched: true, torque_off: false, bus: {mode: 'commissioning', phase: 'waiting_for_bus'}})}});
  await run('liveStart()');
  const pending = run(`liveSwitchMode('commissioning')`);
  assert.doesNotMatch(run('live.notice'), /已.*卸力/);
  await pending;
  assert.match(run('live.error'), /还没确认卸力/);
});

test('B6: 同一份快照反复返回时，超过 500 毫秒就算过期', async () => {
  let frozen = null;
  const {run, advance} = robot({status: now => frozen || commissioning(now)});
  await run('liveStart()');
  assert.equal(run('liveMotorReady()'), true);
  frozen = commissioning(1000);
  for (let i = 0; i < 8; i++) { advance(100); await run('liveRefresh()'); }
  assert.equal(run('liveFresh()'), false);
  assert.equal(run('liveMotorReady()'), false);
  frozen = null; advance(100); await run('liveRefresh()');
  assert.equal(run('liveFresh()'), true);
});

test('B9: 用页面真实的 HOME 检查限位', () => {
  const {run} = robot();
  assert.equal(run('typeof globalThis.HOME'), 'undefined');
  const check = run('liveCheckCaptureWindow(BY.left_ankle, 2048, {angle_deg: 0, direction: 1, min_deg: -20, max_deg: 20})');
  assert.equal(check.ok, false);
  assert.match(check.reason, /HOME/);
});

test('B10 / D3: 不保存密码，清掉旧版明文；后台还有登录信息时自动恢复', async () => {
  const {run, store, requests} = robot({respond: {connect: () => commissioning(1000)}, status: commissioning});
  store['hello-microduck-ssh-password'] = 'old';
  await run('liveStart()');
  await run(`liveConnectRequest({target: 'radxa@duck', port: 22, password: '', socket: '/run/robotd.sock'}, {remember: true})`);
  assert.equal(requests.find(request => request.name === 'connect').body.password, '');
  await run(`liveConnectRequest({target: 'radxa@duck', port: 22, password: 'S3cret', socket: '/run/robotd.sock'}, {remember: true})`);
  assert.doesNotMatch(JSON.stringify({...store, 'hello-microduck-ssh-password': ''}), /S3cret/);
  assert.doesNotMatch(source, /123456789/);
  const next = robot({status: () => ({connected: false, can_reconnect: true}), respond: {reconnect: () => commissioning(1000)}});
  next.store['hello-microduck-autologin'] = '1';
  await next.run('liveStart()');
  assert.equal(next.count('reconnect'), 1);
  assert.equal(next.count('connect'), 0);
});

test('B11: 后台重启后自动换新会话，不会卡在校验失败', async () => {
  let token = 'a', connected = true;
  const {run, requests} = robot({respond: {
    session: () => ({mode: 'real', token}),
    status: (body, headers) => headers['X-Session-Token'] !== token ? {error: '会话校验失败', status: 403} : connected ? commissioning(1000) : {connected: false},
  }});
  await run('liveStart()');
  token = 'b'; connected = false;
  await run('liveRefresh()');
  assert.equal(run('live.token'), 'b');
  assert.equal(run('liveConnected()'), false);
  assert.match(run('live.notice'), /可能仍在上力/);
  assert.equal(requests.filter(request => request.name === 'session').length, 2);
});

test('D2: 已标定的关节回中要输入正确编号', async () => {
  const saved = blank.map(row => ({...row, calibrated: true, min_rad: -1.5, max_rad: 1.5}));
  const {run, count, requests} = robot({calibration: saved, status: commissioning});
  await run('liveStart()');
  await run('liveRefreshCalibration()');
  run(`globalThis.form = {}; liveDialog = () => {}; globalThis.dlg = {close(){}};
    $ = id => id === 'live-center-form' ? form : null;
    globalThis.type = value => form.onsubmit({preventDefault(){}, target: {elements: {ident: {value}}}});
    liveAskCenter(BY.left_knee); type('24')`);
  assert.equal(count('command'), 0);
  assert.match(run('live.error'), /编号不一致/);
  run(`type('23')`);
  assert.equal(requests.find(request => request.name === 'command').body.calibrated_ack, 23);
});

test('D4: 陌生指纹先弹窗核对，确认后带着指纹重试', async () => {
  let calls = 0;
  const {run, requests} = robot({respond: {connect: body => body.fingerprint ? commissioning(1000) : (calls++, {error: '请核对', status: 409, fingerprint: 'SHA256:new', previous_fingerprint: 'SHA256:old'})}});
  await run('liveStart()');
  run('globalThis.ok = {}; globalThis.html = String.raw; liveDialog = text => { globalThis.text = text; }; $ = id => id === "confirmLive" ? ok : null; globalThis.dlg = {close(){}}');
  await run(`liveConnectRequest({target: 'radxa@duck', port: 22, password: 'x', socket: '/s'})`);
  assert.match(run('text'), /SHA256:old[\s\S]*SHA256:new/);
  assert.equal(run('liveConnected()'), false);
  run('ok.onclick()');
  await new Promise(resolve => setImmediate(resolve));
  const last = requests.filter(request => request.name === 'connect').at(-1).body;
  assert.equal(last.fingerprint, 'SHA256:new');
  assert.equal(last.replace_host_key, true);
  assert.equal(calls, 1);
});

test('D8: 掉线保留草稿并自动重连，换机器人才清空', async () => {
  let online = true;
  const {run, count, advance, tick} = robot({status: now => online ? commissioning(now) : {connected: false, can_reconnect: true, reason: '断开'},
    respond: {reconnect: () => online ? commissioning(1000) : {error: '连不上'}}});
  await run('liveStart()');
  run(`live.step = 'pose'; live.selected = 'left_knee'; live.drafts.set('left_knee', {min: '-30'}); live.directions.set('left_knee', -1)`);
  online = false; await run('liveRefresh()');
  assert.equal(run('liveConnected()'), false);
  advance(1100); tick(); await new Promise(resolve => setImmediate(resolve));
  assert.equal(count('reconnect'), 1);
  assert.match(run('live.error'), /秒后再试/);
  online = true; advance(2100); tick(); await new Promise(resolve => setImmediate(resolve));
  assert.equal(run('liveConnected()'), true);
  assert.equal(run('live.step'), 'pose');
  assert.equal(run(`live.drafts.get('left_knee').min`), '-30');
  run(`liveAccept({connected: true, target: 'radxa@other', bus: {}})`);
  assert.equal(run('live.drafts.size + live.directions.size'), 0);
});

test('断开后才到的旧状态不会让页面又变回已连接', async () => {
  const {run} = robot({status: commissioning, respond: {disconnect: () => ({connected: false})}});
  await run('liveStart()');
  // 卸力收尾的读取和断开同时进行：读取先发出，结果后到
  run(`globalThis.realApi = liveApi; globalThis.release = null;
    liveApi = (path, body) => path === 'status' ? new Promise(resolve => { release = () => realApi(path, body).then(resolve); }) : realApi(path, body)`);
  const done = run('live.pendingRead = null; globalThis.off = liveDisconnect(); globalThis.late = liveRefresh(); off');
  assert.equal(await done, true);
  run('release()');
  await run('late');
  assert.equal(run('liveConnected()'), false);
});
