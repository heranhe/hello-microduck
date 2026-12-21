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
    bus: {mode:'commissioning', torque_state:'off', updated_at_us:1000,
      last_sample:{at_us:950, servos:[{id:20, joint:joint.key, position_raw:2050}]}},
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
  assert.equal(run(`nodes['live-relax'].disabled`), true);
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

test('relax in motion mode succeeds cleanly without a mode error', async () => {
  const requests = [];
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
      if (route === '/api/command') return {ok:true, json:async () => ({result:{ok:true, torque:'off'}})};
      if (route === '/api/calibration') return {ok:true, json:async () => ({result:{calibration:{joints:[]}}})};
      return {ok:true, json:async () => ({result:{
        connected: true, target: 'radxa@fixture.local',
        bus: {mode: 'motion', phase: 'control', fresh_sample: true, native: {
          sample_age_ms: 10, torque_state_confirmed: false,
          joints: [{id: 20, name: joint.key, position_raw: 2048, position_rad: 0, feedback_fresh: true, sample_age_ms: 10}],
        }},
      }})};
    },
    localStorage: {getItem(){return 'local-fixture-example'}, setItem(){}},
  });
  vm.runInContext(source, context);
  const run = input => vm.runInContext(input, context);
  run('liveUpdate = () => {}');
  await run('liveStart()');
  await run(`liveOperate({action:'relax'}, 'robotd 已确认卸力。')`);
  assert.equal(run('live.error'), '');
  assert.equal(run('live.notice'), 'robotd 已确认卸力。');
  assert.equal(requests.find(r => r.route === '/api/command').body.action, 'relax');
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
        return {ok:true, json:async () => ({result:{switched:true, already:false, mode, bus:{mode, torque_state:'off', updated_at_us:1000, last_sample:{at_us:990, servos:[{id:20, joint:joint.key, position_raw:2048}]}}}})};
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
    action: 'capture', id: 24, supported: true, angle_deg: 0, direction: -1, min_deg: -70, max_deg: 70,
  });
  assert.deepStrictEqual(JSON.parse(JSON.stringify(run('liveCapturePayload(mouth)'))), {
    action: 'capture', id: 34, supported: true, angle_deg: 0, direction: 1, min_deg: -5, max_deg: 30,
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
