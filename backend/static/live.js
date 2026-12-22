'use strict';

// This adapter is loaded by the local service only. The demo keeps its own state.
const STORAGE_KEYS = {
  target: 'hello-microduck-target',
  port: 'hello-microduck-port',
  socket: 'hello-microduck-socket',
  remember: 'hello-microduck-remember',
  autologin: 'hello-microduck-autologin',
};
function liveReadStore(key) {
  try { return typeof localStorage !== 'undefined' ? localStorage.getItem(key) : null; }
  catch (_) { return null; }
}
function liveWriteStore(key, value) {
  try {
    if (typeof localStorage === 'undefined') return;
    if (value == null) localStorage.removeItem(key);
    else localStorage.setItem(key, String(value));
  } catch (_) {}
}
const liveSavedRemember = () => liveReadStore(STORAGE_KEYS.remember) !== '0';
// 旧版本会把 SSH 密码明文存进浏览器，打开新版时清掉。
liveWriteStore('hello-microduck-ssh-password', null);
const live = {
  mode: true, step: 'connect', selected: null,
  target: liveReadStore(STORAGE_KEYS.target) || '',
  port: Number(liveReadStore(STORAGE_KEYS.port)) || 22,
  socket: liveReadStore(STORAGE_KEYS.socket) || '/run/robotd.sock',
  remember: liveSavedRemember(),
  token: '', report: null, receivedAt: -Infinity,
  epoch: 0, busy: false, relaxing: 0, relaxState: null, switchingTo: null, pendingRead: null,
  starting: false, sessionFailed: false, drafts: new Map(), robot: null,
  directions: new Map(), measure: null, stamp: null, stampAt: -Infinity,
  canReconnect: false, reconnecting: false, reconnectTries: 0, reconnectDue: Infinity, resumeStep: null,
  calibration: null, pendingCalibration: null, calibrationDue: 0,
  readDue: 0, panelDue: 0, feedbackVisible: false, feedbackError: '',
  error: '', notice: '', hasConnected: false, visited: new Set(),
};

async function liveApi(path, body, renewed = false) {
  const options = body === undefined ? {} : {
    method: 'POST', headers: {'Content-Type': 'application/json', 'X-Session-Token': live.token},
    body: JSON.stringify(body),
  };
  if (path === 'status' || path === 'session') options.signal = AbortSignal.timeout(8000);
  let response;
  try {
    response = await fetch(`/api/${path}`, options);
  } catch (error) {
    if (error.name === 'TimeoutError') throw error;
    throw new Error('本机后台没有响应，请确认中控启动器仍在运行');
  }
  const data = await response.json();
  // 后台重启后旧令牌失效。403 说明请求没有执行，换新令牌重发一次是安全的。
  if (response.status === 403 && body !== undefined && !renewed) {
    const session = await liveApi('session');
    if (session.mode === 'real' && session.token) {
      live.token = session.token;
      return liveApi(path, body, true);
    }
  }
  if (!response.ok) {
    const error = new Error(data.error || '本机服务请求失败');
    error.fingerprint = data.fingerprint;
    error.previousFingerprint = data.previous_fingerprint;
    error.sudoRequired = Boolean(data.sudo_required);
    throw error;
  }
  return body === undefined ? data : data.result;
}

const liveLocked = () => live.busy || live.relaxing > 0;
const liveConnected = () => live.report?.connected === true;
const liveSample = () => live.report?.bus?.last_sample;
const liveCalibration = () => live.calibration?.calibration;
const liveCalRow = joint => liveCalibration()?.joints?.find(row => row.id === joint.id);
const liveSaved = joint => liveCalibration()?.joints?.find(row => row.id === joint.id && row.calibrated);
const liveNative = () => live.report?.bus?.native || live.report?.bus;
const liveR2D = 180 / Math.PI;
const feedbackMaxAgeMs = 500;
const ENCODER_MARGIN_WARN = 57;

function liveRound2(value) {
  return Math.round(value * 100) / 100;
}

function liveJointDefaults(joint) {
  const saved = liveSaved(joint);
  // 未标定关节的 row.direction 是固件占位值，不能当作方向；只认已保存或本次实测的结果。
  const measured = live.directions.get(joint.key);
  const direction = [1, -1].includes(measured) ? measured
    : [1, -1].includes(saved?.direction) ? saved.direction : null;
  const hasSavedLimits = Number.isFinite(saved?.min_rad) && Number.isFinite(saved?.max_rad)
    && saved.min_rad < saved.max_rad;
  const min_deg = hasSavedLimits ? liveRound2(saved.min_rad * liveR2D) : joint.lo;
  const max_deg = hasSavedLimits ? liveRound2(saved.max_rad * liveR2D) : joint.hi;
  return {
    angle_deg: 0,
    direction,
    min_deg,
    max_deg,
    source: measured ? 'measured' : direction ? 'saved' : 'none',
    limits: hasSavedLimits ? 'saved' : 'model',
    hasSaved: Boolean(saved),
  };
}

function liveCapturePayload(joint, overrides = null) {
  const base = liveJointDefaults(joint);
  const num = (value, fallback) => {
    const parsed = value === '' || value == null ? NaN : Number(value);
    return Number.isFinite(parsed) ? parsed : fallback;
  };
  const chosen = Number(overrides?.direction);
  const direction = chosen === 1 || chosen === -1 ? chosen : base.direction;
  return {
    action: 'capture',
    id: joint.id,
    supported: true,
    angle_deg: num(overrides?.angle_deg ?? overrides?.angle, base.angle_deg),
    direction,
    direction_measured: direction === 1 || direction === -1,
    min_deg: num(overrides?.min_deg ?? overrides?.min, base.min_deg),
    max_deg: num(overrides?.max_deg ?? overrides?.max, base.max_deg),
  };
}

function liveCheckCaptureWindow(joint, raw, params) {
  if (!Number.isInteger(raw)) {
    return {ok: false, level: 'bad', reason: '暂无实时舵机位置反馈'};
  }
  if (raw < 0 || raw > 4095) {
    return {ok: false, level: 'bad', reason: `当前读数 ${raw} 超出 0～4095 单圈范围，请先处理该舵机多圈偏移或装配`};
  }
  const {angle_deg, direction, min_deg, max_deg} = params || {};
  if (direction !== 1 && direction !== -1) {
    return {ok: false, level: 'bad', reason: '还没测过方向。请先点「测方向」，再标定'};
  }
  if (![angle_deg, min_deg, max_deg].every(Number.isFinite) || !(min_deg < max_deg) || angle_deg < min_deg || angle_deg > max_deg) {
    return {ok: false, level: 'bad', reason: '角度范围需满足 最小值 < 最大值，且包含已知角度'};
  }
  const zeroExact = raw - direction * (angle_deg / 360) * 4096;
  if (zeroExact < 0 || zeroExact > 4095) {
    return {ok: false, level: 'bad', reason: `推算零位 ${Math.round(zeroExact)} 超出 0～4095，请检查角度和方向`};
  }
  const zeroRaw = Math.round(zeroExact);
  const e1 = zeroRaw + direction * (min_deg / 360) * 4096;
  const e2 = zeroRaw + direction * (max_deg / 360) * 4096;
  const lo = Math.min(e1, e2);
  const hi = Math.max(e1, e2);
  if (lo < 0 || hi > 4095) {
    const safeMin = Math.ceil((direction > 0 ? -zeroRaw : -(4095 - zeroRaw)) * 360 / 4096);
    const safeMax = Math.floor((direction > 0 ? 4095 - zeroRaw : zeroRaw) * 360 / 4096);
    return {
      ok: false,
      level: 'bad',
      safeMin,
      safeMax,
      reason: `按当前零位 ${zeroRaw} 与限位（${min_deg}°～${max_deg}°）会跨出 0～4095 单圈边界（${Math.round(lo)}～${Math.round(hi)}）；单圈最多可容纳 ${safeMin}°～${safeMax}°，请检查机械装配或在单颗高级参数中调整限位`,
    };
  }
  // HOME 是页面脚本里的 const，不会挂到 globalThis 上。
  const homeDeg = typeof HOME !== 'undefined' && Number.isFinite(HOME[joint.key]) ? HOME[joint.key] : 0;
  if (homeDeg < min_deg - 1e-6 || homeDeg > max_deg + 1e-6) {
    return {ok: false, level: 'bad', reason: `限位 ${min_deg}°～${max_deg}° 未包含官方 HOME 角度（${homeDeg}°）`};
  }
  const margin = Math.round(Math.min(lo, 4095 - hi));
  if (margin < ENCODER_MARGIN_WARN) {
    return {
      ok: true,
      level: 'warn',
      zeroRaw,
      margin,
      reason: `零位预检通过，但距编码器边界余量仅约 ${(margin * 360 / 4096).toFixed(1)}°（${margin} 格）`,
    };
  }
  return {
    ok: true,
    level: 'ok',
    zeroRaw,
    margin,
    reason: `零位预检通过（将保存零位 ${zeroRaw} · 方向 ${direction > 0 ? '+1' : '−1'} · 限位 ${min_deg}°～${max_deg}°）`,
  };
}

function liveAge(now) {
  const bus = live.report?.bus;
  const elapsed = now - live.receivedAt;
  if (!liveConnected() || !bus || !Number.isFinite(elapsed) || elapsed < 0) return Infinity;
  if (bus.mode === 'motion') {
    const age = liveNative()?.sample_age_ms;
    return bus.phase === 'control' && bus.fresh_sample !== false && Number.isFinite(age) && age >= 0
      ? Math.max(age + elapsed, liveStalled(now)) : Infinity;
  }
  const age = (bus.updated_at_us - liveSample()?.at_us) / 1000;
  return Number.isFinite(age) && age >= 0 ? Math.max(age + elapsed, liveStalled(now)) : Infinity;
}

// robotd 卡住时会反复返回同一份快照。快照多久没前进，读数就有多旧。
const liveStalled = now => live.stamp == null ? 0 : now - live.stampAt;
function liveTrackStamp(bus, at) {
  const mark = bus?.updated_at_us ?? bus?.cycle;
  const stamp = mark == null ? null : `${bus.mode}:${bus.session ?? ''}:${mark}`;
  if (stamp !== live.stamp) {
    live.stamp = stamp;
    live.stampAt = Number.isFinite(at) ? at : performance.now();
  }
}

const liveFresh = (now = performance.now()) => liveAge(now) <= feedbackMaxAgeMs;

function liveServo(joint, now = performance.now()) {
  if (!liveFresh(now)) return null;
  const motionMode = live.report.bus.mode === 'motion';
  const rows = motionMode ? liveNative()?.joints : liveSample()?.servos;
  if (!Array.isArray(rows)) return null;
  const row = rows.find(item => item?.id === joint.id && (item.joint || item.name) === joint.key);
  if (!Number.isInteger(row?.position_raw)) return null;
  if (motionMode && (row.feedback_fresh === false
      || row.sample_age_ms + now - live.receivedAt > feedbackMaxAgeMs)) return null;
  return row;
}

function liveTorqueLabel() {
  const bus = live.report?.bus;
  const native = liveNative();
  if (bus?.mode !== 'motion') {
    if (bus?.torque_state) return {off: '已卸力', single_joint_enabled: '单颗已上力'}[bus.torque_state] || '未确认';
    if (bus?.torque_state_confirmed === false || bus?.torque_enabled === false
        || native?.torque_state_confirmed === false || native?.torque_enabled === false) return '已卸力';
    return '未确认';
  }
  const confirmed = native?.torque_state_confirmed ?? bus?.torque_state_confirmed;
  return confirmed === true ? '已上力' : confirmed === false ? '已卸力' : '未确认';
}

function liveTorqueOff() {
  const bus = live.report?.bus;
  const native = liveNative();
  return bus?.torque_state === 'off' || bus?.torque_state_confirmed === false
    || bus?.torque_enabled === false || native?.torque_state_confirmed === false
    || native?.torque_enabled === false;
}

function liveMotorReady() {
  const bus = live.report?.bus;
  return liveConnected() && liveFresh() && bus?.mode === 'commissioning' && liveTorqueOff()
    && !bus.torque_off_pending && !bus.motion;
}
function livePose(now = performance.now()) {
  return Object.fromEntries(J.map(joint => {
    const row = liveServo(joint, now);
    if (Number.isFinite(row?.position_rad)) return [joint.key, row.position_rad || 0];
    const saved = liveSaved(joint);
    const angle = saved && row ? saved.direction * (row.position_raw - saved.zero_raw) * K : 0;
    return [joint.key, Number.isFinite(angle) ? (angle || 0) : 0];
  }));
}

function liveImuGravity(now = performance.now()) {
  if (!liveFresh(now)) return null;
  const imu = liveSample()?.imu || liveNative()?.imu || live.report?.bus?.imu;
  const g = (imu && imu.valid !== false && imu.ready !== false && Array.isArray(imu.gravity))
    ? imu.gravity
    : (Array.isArray(liveNative()?.projected_gravity) ? liveNative().projected_gravity : null);
  if (!Array.isArray(g) || g.length !== 3 || !g.every(Number.isFinite)) return null;
  const n = Math.hypot(g[0], g[1], g[2]);
  return n >= 0.1 ? [g[0] / n, g[1] / n, g[2] / n] : null;
}

function liveGravityQuaternion(g) {
  if (!Array.isArray(g) || g.length !== 3 || !g.every(Number.isFinite)) return null;
  const n = Math.hypot(g[0], g[1], g[2]);
  if (n < 0.1) return null;
  const x = g[0] / n, y = g[1] / n, z = g[2] / n, dot = -z;
  if (dot < -0.999999) return [0, 1, 0, 0];
  const raw = [1 + dot, -y, x, 0];
  const qn = Math.hypot(raw[0], raw[1], raw[2], raw[3]);
  return [raw[0] / qn, raw[1] / qn, raw[2] / qn, raw[3] / qn];
}

const liveImuState = {report: null, mode: null, from: null, target: null, quat: null, startedAt: 0};
function liveModelImuQuat(now = performance.now()) {
  const connected = liveConnected();
  const mode = live.report?.bus?.mode || null;
  if (!connected) {
    liveImuState.report = null;
    liveImuState.mode = null;
    liveImuState.from = liveImuState.target = liveImuState.quat = null;
    return null;
  }
  if (liveImuState.mode !== mode) {
    liveImuState.mode = mode;
    liveImuState.from = liveImuState.target = liveImuState.quat = null;
  }
  if (liveImuState.report !== live.report) {
    const g = liveImuGravity(now);
    const next = liveGravityQuaternion(g);
    liveImuState.report = live.report;
    if (next) {
      if (!liveImuState.quat || reduced) {
        liveImuState.from = liveImuState.target = liveImuState.quat = next;
      } else {
        liveImuState.from = liveImuState.quat;
        liveImuState.target = next;
        liveImuState.startedAt = now;
      }
    }
  }
  if (!liveImuState.quat) return null;
  if (liveImuState.quat === liveImuState.target) return liveImuState.quat;
  const progress = Math.min(1, (now - liveImuState.startedAt) / 65);
  if (progress >= 1) return liveImuState.quat = liveImuState.target;
  if (progress <= 0) return liveImuState.quat;
  const a = liveImuState.from;
  let b = liveImuState.target;
  let dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
  if (dot < 0) { b = [-b[0], -b[1], -b[2], -b[3]]; dot = -dot; }
  const out = [
    a[0] + (b[0] - a[0]) * progress,
    a[1] + (b[1] - a[1]) * progress,
    a[2] + (b[2] - a[2]) * progress,
    a[3] + (b[3] - a[3]) * progress,
  ];
  const n = Math.hypot(out[0], out[1], out[2], out[3]) || 1;
  return liveImuState.quat = [out[0] / n, out[1] / n, out[2] / n, out[3] / n];
}

const liveModel = {report: null, calibration: null, from: null, target: null, pose: null, startedAt: 0};
function liveModelPose(now) {
  const connected = liveConnected();
  if (!connected || liveFresh(now)) {
    if (!liveModel.target || liveModel.report !== live.report || liveModel.calibration !== live.calibration) {
      const target = livePose(now);
      liveModel.report = live.report;
      liveModel.calibration = live.calibration;
      if (!connected || !liveModel.pose || reduced) {
        liveModel.from = liveModel.target = liveModel.pose = target;
      } else if (J.some(joint => target[joint.key] !== liveModel.target[joint.key])) {
        liveModel.from = liveModel.pose;
        liveModel.target = target;
        liveModel.startedAt = now;
      }
    }
  }
  if (!liveModel.pose) return liveModel.pose = liveModel.target = livePose(now);
  if (liveModel.pose === liveModel.target) return liveModel.pose;
  const progress = Math.min(1, (now - liveModel.startedAt) / 65);
  if (progress === 1) return liveModel.pose = liveModel.target;
  if (progress === 0) return liveModel.pose;
  liveModel.pose = Object.fromEntries(J.map(({key}) => [
    key, liveModel.from[key] + (liveModel.target[key] - liveModel.from[key]) * progress,
  ]));
  return liveModel.pose;
}

function liveAccept(report, requestedAt = performance.now()) {
  if (report?.connected !== true) {
    live.canReconnect = report?.can_reconnect === true;
    if (liveConnected()) {
      live.error = '';
      live.notice = report?.reason || '连接已断开。舵机可能仍在上力，请扶住机器人。';
      if (live.canReconnect) {
        live.resumeStep = live.step;
        live.reconnectTries = 0;
        live.reconnectDue = performance.now() + 1000;
      }
    }
    live.report = null;
    live.receivedAt = -Infinity;
    live.calibration = null;
    live.feedbackError = '';
    live.step = 'connect';
    live.measure = null;
    live.stamp = null;
    return;
  }
  live.hasConnected = true;
  live.canReconnect = true;
  live.reconnectDue = Infinity;
  live.report = report;
  live.target = report.target || live.target;
  if (live.robot !== live.target) {
    // 换了一台机器人，草稿和实测方向都不能带过去；同一台掉线重连则保留。
    live.robot = live.target;
    live.drafts.clear();
    live.directions.clear();
    live.visited.clear();
    live.selected = null;
  }
  liveTrackStamp(report.bus, requestedAt);
  // Conservatively include the request's transit time in the sample age.
  live.receivedAt = requestedAt;
}

function liveRefresh() {
  if (live.pendingRead) return live.pendingRead;
  const wasConnected = liveConnected();
  const hadFeedbackError = Boolean(live.feedbackError);
  const prevMode = live.report?.bus?.mode;
  const prevPhase = live.report?.bus?.phase;
  const prevTorqueOff = liveTorqueOff();
  const prevReady = liveMotorReady();
  const requestedAt = performance.now();
  const epoch = live.epoch;
  live.pendingRead = (async () => {
    try {
      const report = await liveApi('status', {});
      // 等待期间断开过或换了连接，这份旧状态不能让页面又变回“已连接”。
      if (epoch !== live.epoch) return;
      liveAccept(report, requestedAt);
      live.feedbackError = '';
      live.readDue = 0;
    } catch (error) {
      if (epoch !== live.epoch) return;
      live.receivedAt = -Infinity;
      live.feedbackError = error.name === 'TimeoutError' ? '状态读取超时，正在重试…' : error.message;
      live.readDue = performance.now() + 1000;
    }
  })().finally(() => {
    live.pendingRead = null;
    if (!live.mode) return;
    const feedbackChanged = hadFeedbackError !== Boolean(live.feedbackError);
    const activeEl = typeof document !== 'undefined' ? document.activeElement : null;
    const editingCapture = Boolean(activeEl && activeEl.closest?.('#live-capture'));
    const modeUiChanged = ['pose', 'imu', 'done'].includes(live.step) && !editingCapture && (
      prevMode !== live.report?.bus?.mode
      || prevPhase !== live.report?.bus?.phase
      || prevTorqueOff !== liveTorqueOff()
      || prevReady !== liveMotorReady()
    );
    if (wasConnected !== liveConnected() || (feedbackChanged && live.step === 'connect') || modeUiChanged) {
      render();
      return;
    }
    liveMeasureTick();
    const now = performance.now();
    if (feedbackChanged || now >= live.panelDue || liveFresh(now) !== live.feedbackVisible) liveUpdate();
  });
  return live.pendingRead;
}

function liveRefreshCalibration() {
  if (live.pendingCalibration) return live.pendingCalibration;
  live.pendingCalibration = liveApi('calibration', {})
    .then(value => { if (liveConnected()) live.calibration = value; })
    .catch(() => { live.calibration = null; })
    .finally(() => {
      live.pendingCalibration = null;
      live.calibrationDue = performance.now() + 5000;
      if (live.mode) liveUpdate();
    });
  return live.pendingCalibration;
}

async function liveStart() {
  if (live.starting || live.token) return;
  live.starting = true;
  liveUpdate();
  try {
    const session = await liveApi('session');
    if (session.mode !== 'real' || !session.token) throw new Error('未能建立实机会话');
    live.token = session.token;
    live.sessionFailed = false;
    await liveRefresh();
    // 登录信息只在后台内存里；后台没重启过，刷新页面就能直接恢复。
    if (!liveConnected() && live.canReconnect && liveReadStore(STORAGE_KEYS.autologin) === '1') await liveReconnect();
    setInterval(() => {
      const now = performance.now();
      if (live.mode && !liveConnected() && now >= live.reconnectDue) liveReconnect();
      if (!live.mode || !liveConnected()) return;
      if (liveFresh(now) !== live.feedbackVisible) liveUpdate();
      if (live.busy) return;
      if (now >= live.readDue) liveRefresh();
      if (now >= live.calibrationDue) liveRefreshCalibration();
    }, 100);
  } catch {
    live.sessionFailed = true;
  } finally {
    live.starting = false;
    liveUpdate();
  }
}

function liveEnter(step) {
  live.calibration = null;
  live.feedbackError = '';
  live.readDue = 0;
  live.step = step;
  live.resumeStep = null;
  render();
  liveFocusHeading();
  liveRefresh();
  liveRefreshCalibration();
}

async function liveConnectRequest(request, {remember = live.remember, form = null} = {}) {
  if (!live.token || live.busy) return;
  live.reconnectDue = Infinity;
  Object.assign(live, {target: request.target, port: request.port, socket: request.socket, remember, busy: true, error: '', notice: '正在连接 SSH 并读取 robotd…'});
  liveUpdate();
  let hostKey = null;
  try {
    await live.pendingRead;
    const report = await liveApi('connect', request);
    live.epoch++;
    liveAccept(report, -Infinity);
    live.notice = report.warning || '';
    liveWriteStore(STORAGE_KEYS.remember, remember ? '1' : '0');
    for (const key of ['target', 'port', 'socket']) liveWriteStore(STORAGE_KEYS[key], remember ? request[key] : null);
    liveWriteStore(STORAGE_KEYS.autologin, '1');
    liveEnter('check');
  } catch (error) {
    if (error.fingerprint) hostKey = error;
    else if (form?.elements?.password) form.elements.password.value = '';
    live.error = hostKey ? '' : error.message;
    live.notice = '';
  } finally {
    live.busy = false;
    liveUpdate();
  }
  if (hostKey) liveConfirmHostKey(hostKey, request, {remember, form});
}

function liveConfirmHostKey(error, request, options) {
  const {fingerprint, previousFingerprint: previous} = error;
  const address = String(request.target).split('@')[1];
  liveDialog(html`<h2>${previous ? '主机指纹变了' : '第一次连接，请核对指纹'}</h2>
    <p>${previous ? '只有刚重刷过系统卡或换过主板时才继续。否则可能连到了别的设备，请取消并核对 IP。' : '确认连到的是你自己的机器人。确认之前，密码不会发出去。'}</p>
    <dl class="keys"><dt>地址</dt><dd>${address}</dd>${previous ? html`<dt>上次</dt><dd class="fp">${previous}</dd>` : ''}<dt>${previous ? '这次' : '指纹'}</dt><dd class="fp">${fingerprint}</dd></dl>
    <p class="hint">在机器人终端执行 <code>for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $f; done</code>，其中一行应该和上面一致。</p>
    <div class="dlgbtns"><button class="btn" id="closeDlg">取消</button><button class="btn main" id="confirmLive">${previous ? '已核对，更新指纹' : '指纹一致，继续'}</button></div>`);
  $('confirmLive').onclick = () => {
    dlg.close();
    liveConnectRequest({...request, fingerprint, ...(previous ? {replace_host_key: true} : {})}, options);
  };
}

const RECONNECT_DELAYS = [2, 4, 8, 15, 30, 30, 60];
async function liveReconnect() {
  if (!live.token || live.busy || live.reconnecting || liveConnected()) return;
  live.reconnecting = live.busy = true;
  live.reconnectDue = Infinity;
  live.error = '';
  live.notice = `正在重新连接 ${live.target}…`;
  liveUpdate();
  try {
    await live.pendingRead;
    const report = await liveApi('reconnect', {});
    live.epoch++;
    liveAccept(report, -Infinity);
    live.notice = '已重新连接。';
    liveEnter(live.resumeStep && live.resumeStep !== 'connect' ? live.resumeStep : 'check');
  } catch (error) {
    const delay = RECONNECT_DELAYS[live.reconnectTries++];
    live.notice = '';
    if (delay) {
      live.reconnectDue = performance.now() + delay * 1000;
      live.error = `还没连上，${delay} 秒后再试。${error.message}`;
    } else {
      live.error = `自动重连已停止，请点右上角「重连」或重新登录。${error.message}`;
    }
  } finally {
    live.reconnecting = live.busy = false;
    liveUpdate();
  }
}

async function liveConnect(form) {
  if (!live.token || live.busy) return;
  const values = new FormData(form);
  const remember = form?.elements?.remember ? Boolean(form.elements.remember.checked) : live.remember;
  await liveConnectRequest({
    target: String(values.get('target')).trim(), port: Number(values.get('port')),
    password: values.get('password'), socket: String(values.get('socket')).trim(),
  }, {remember, form});
}

// ───── 停止并卸力：一次点击就发出，不受其他操作影响，回读确认后才报成功 ─────
async function liveRelax() {
  if (!live.token || !(liveConnected() || live.canReconnect)) return;
  if (typeof dlg !== 'undefined' && dlg?.open) dlg.close();
  live.relaxing++;
  live.measure = null;
  live.reconnectDue = Infinity;
  live.relaxState = {kind: 'wait', text: '正在卸力，请继续托住机身…'};
  const mine = live.relaxState;
  liveRelaxUpdate();
  liveUpdate();
  let next;
  try {
    const result = await liveApi('command', {action: 'relax'});
    next = result?.confirmed === true
      ? {kind: 'ok', at: performance.now(), text: '已确认全部卸力。'}
      : {kind: 'bad', text: '没有确认卸力，舵机可能仍有力。请继续托住机身，再按一次；仍不行就断开电池。'};
  } catch (error) {
    next = {kind: 'bad', text: `卸力没有成功：${error.message}。请托住机身，再按一次；仍不行就断开电池。`};
  }
  live.relaxing--;
  // 连按时只显示最后一次的结果。
  if (live.relaxState === mine) live.relaxState = next;
  // 立刻解锁其他按钮，不等后面的回读
  liveUpdate();
  liveRelaxUpdate();
  if (liveConnected()) {
    await live.pendingRead;
    await liveRefresh();
  } else if (live.canReconnect) {
    live.reconnectDue = performance.now() + 1000;
  }
  liveUpdate();
}

function liveRelaxUpdate() {
  const button = $('live-relax'), status = $('live-relax-status');
  if (button) {
    button.hidden = !live.mode || !(liveConnected() || live.canReconnect);
    button.disabled = false;
  }
  if (!status) return;
  // 确认卸力后又上了力，旧的“已确认”就不能再显示。
  if (live.relaxState?.kind === 'ok' && live.receivedAt > live.relaxState.at && liveConnected() && liveFresh() && !liveTorqueOff()) live.relaxState = null;
  const state = live.mode ? live.relaxState : null;
  status.hidden = !state;
  status.className = `estop-status ${state?.kind || ''}`;
  if (status.textContent !== (state?.text || '')) status.textContent = state?.text || '';
}

// ───── 测方向：按箭头把关节往正方向掰，用编码器增减判断 +1 / −1 ─────
const MEASURE_COUNTS = 114; // 约 10°
const liveUnwrap = delta => ((delta + 2048 + 4096 * 4) % 4096) - 2048;
function liveMeasureStart(joint) {
  if (!liveMotorReady()) {
    live.error = '请先切到标定模式并确认卸力，再测方向。';
    liveUpdate();
    return;
  }
  const from = Object.fromEntries(J.map(item => [item.key, liveServo(item)?.position_raw]));
  if (!Number.isInteger(from[joint.key])) {
    live.error = `${joint.id} 号没有有效读数，暂时不能测方向。`;
    liveUpdate();
    return;
  }
  live.measure = {key: joint.key, from, moved: 0};
  live.error = '';
  live.notice = '';
  render();
}

function liveMeasureTick() {
  const m = live.measure;
  if (!m) return;
  if (!liveMotorReady()) {
    // 反馈短暂过期就等下一次；上力或离开标定模式则作废。
    if (!liveConnected() || live.report?.bus?.mode !== 'commissioning' || (liveFresh() && !liveTorqueOff())) {
      live.measure = null;
      render();
    }
    return;
  }
  const deltas = J.map(joint => {
    const raw = liveServo(joint)?.position_raw;
    return {joint, delta: Number.isInteger(raw) && Number.isInteger(m.from[joint.key]) ? liveUnwrap(raw - m.from[joint.key]) : 0};
  });
  const own = deltas.find(item => item.joint.key === m.key);
  const other = deltas.filter(item => item !== own).sort((a, b) => Math.abs(b.delta) - Math.abs(a.delta))[0];
  m.moved = own.delta;
  m.other = other && Math.abs(other.delta) >= MEASURE_COUNTS ? other.joint : null;
  if (Math.abs(own.delta) < MEASURE_COUNTS) return;
  if (m.other && Math.abs(other.delta) > Math.abs(own.delta) / 2) return;
  const direction = own.delta > 0 ? 1 : -1;
  live.directions.set(m.key, direction);
  const draft = live.drafts.get(m.key);
  if (draft) delete draft.direction;
  live.measure = null;
  live.notice = `${own.joint.id} 号方向已测出：${direction > 0 ? '+1' : '−1'}。请把关节摆回零位再标定。`;
  render();
}

async function liveOperate(payload, success) {
  if (!liveConnected() || liveLocked() || !liveMotorReady()) return;
  const selected = live.selected, draft = live.drafts.get(selected);
  live.busy = true;
  live.error = '';
  live.notice = '等待 robotd 回执…';
  liveUpdate();
  try {
    const result = await liveApi('command', payload);
    if (payload.action === 'capture') {
      if (result?.saved !== true) throw new Error('robotd 未确认写入标定');
      if (live.drafts.get(selected) === draft) live.drafts.delete(selected);
    }
    live.notice = success;
  } catch (error) {
    live.error = `${error.message}。请核对实机状态后再操作。`;
    live.notice = '';
  } finally {
    // Always read back after the command, including when its reply was lost.
    const readBack = async () => {
      await live.pendingRead;
      await liveRefresh();
    };
    const readCalibration = async () => {
      await live.pendingCalibration;
      await liveRefreshCalibration();
    };
    await Promise.all([
      readBack(),
      ...(['capture', 'verify-imu'].includes(payload.action) ? [readCalibration()] : []),
    ]);
    live.busy = false;
    liveUpdate();
  }
}

async function liveSwitchMode(target, sudoPassword = null) {
  if (!liveConnected() || liveLocked()) return;
  if (target !== 'commissioning' && target !== 'motion') return;
  live.busy = true;
  live.switchingTo = target;
  live.error = '';
  live.notice = target === 'commissioning'
    ? '正在请求卸力并重启 robotd，约 5–12 秒。请一直扶稳机身，不要断电…'
    : '正在校验标定并重启 robotd 进入 motion 运动模式（约 5–12 秒，请勿断电）…';
  liveUpdate();
  let promptReason = null;
  let switchedOk = false;
  try {
    const body = {target, supported: true};
    if (sudoPassword) body.sudo_password = sudoPassword;
    const requestedAt = performance.now();
    const result = await liveApi('switch-mode', body);
    if (result?.bus) {
      liveAccept({connected: true, target: live.target, bus: result.bus}, requestedAt);
    }
    switchedOk = true;
    const off = result?.torque_off === true;
    live.notice = target === 'motion' ? '已在 motion 运动模式。'
      : off ? '已在 commissioning 标定模式，并确认全部卸力，可以标定。' : '';
    live.error = target === 'commissioning' && !off
      ? '已在 commissioning 标定模式，但还没确认卸力。请继续托住机身，等「检查」页显示已卸力。' : '';
  } catch (error) {
    if (error.sudoRequired) {
      promptReason = error.message;
      live.notice = '';
    } else {
      live.error = error.message;
      live.notice = '';
    }
  } finally {
    live.switchingTo = null;
    live.busy = false;
    if (promptReason) {
      liveUpdate();
      livePromptSudo(target, promptReason);
      return;
    }
    if (switchedOk && live.mode && typeof render === 'function') {
      render();
    } else {
      liveUpdate();
    }
    // Refresh telemetry & calibration right away in background without blocking the mode flip UI.
    Promise.all([
      (async () => { await live.pendingRead; await liveRefresh(); })(),
      (async () => { await live.pendingCalibration; await liveRefreshCalibration(); })(),
    ]).catch(() => {});
  }
}

function livePromptSudo(target, reason) {
  if (typeof dlg === 'undefined' || !dlg || typeof mount !== 'function') {
    live.error = reason;
    liveUpdate();
    return;
  }
  const title = target === 'commissioning' ? '输入机器人 sudo 密码（切到标定模式）' : '输入机器人 sudo 密码（切到运动模式）';
  liveDialog(html`<h2>${title}</h2><p>${reason}</p>
    <form id="live-sudo-form" class="stack">
      <div class="field"><label for="live-sudo-input">sudo 密码（仅内存使用，不保存）</label><input id="live-sudo-input" type="password" name="sudo_password" autocomplete="off" required></div>
      <div class="dlgbtns"><button class="btn" type="button" id="closeDlg">取消</button><button class="btn main" type="submit">确认切换</button></div>
    </form>`);
  $('live-sudo-input')?.focus();
  $('live-sudo-form').onsubmit = event => {
    event.preventDefault();
    const pw = event.target.elements.sudo_password.value;
    event.target.elements.sudo_password.value = '';
    dlg.close();
    if (pw) liveSwitchMode(target, pw);
  };
}

function liveStep(next) {
  if (liveLocked()) return;
  if (next !== 'connect' && !liveConnected()) {
    live.error = '请先连接机器人。';
    liveUpdate();
    return;
  }
  live.step = next;
  live.measure = null;
  live.error = '';
  live.notice = '';
  render();
  liveFocusHeading();
}

function liveFocusHeading() {
  const heading = $('panel')?.querySelector('h1');
  if (!heading) return;
  heading.tabIndex = -1;
  heading.focus();
}

function liveSelect(key, focusButton = false) {
  if (!BY[key] || live.selected === key || liveLocked()) return;
  live.selected = key;
  live.measure = null;
  render();
  if (focusButton) $('panel').querySelector(`[data-j="${key}"]`)?.focus();
}

function liveRememberDraft(field) {
  if (field.form?.id !== 'live-capture' || !['angle', 'direction', 'min', 'max'].includes(field.name)) return;
  live.drafts.set(live.selected, {...live.drafts.get(live.selected), [field.name]: field.value});
}

function liveConnectionPanel() {
  if (liveConnected()) {
    const waiting = Boolean(live.feedbackError);
    return html`<h1>${waiting ? '等待机器人响应' : '已连接机器人'}</h1><p class="say">${live.target}<span id="live-connection-mode"></span></p><div class="spring"></div><button class="btn main" data-a="liveStep" data-k="check" ${waiting ? 'disabled' : ''}>检查舵机</button>`;
  }
  return html`<h1>连接 MicroDuck</h1><p class="say">确认机器人主板已通电并完成启动，电脑和机器人在同一局域网，再填写机器人 SSH 账户。</p>
    <form id="live-connection" class="stack">
      <div class="field"><label for="live-target">SSH 地址</label><input name="target" id="live-target" value="${live.target}" placeholder="radxa@机器人IP" autocomplete="username" autocapitalize="off" spellcheck="false" required></div>
      <div class="field"><label for="live-password">SSH 密码</label><input name="password" id="live-password" type="password" autocomplete="current-password" placeholder="已配置密钥时可留空"></div>
      <label class="support-check"><input type="checkbox" name="remember" id="live-remember" ${live.remember ? 'checked' : ''}>记住机器人地址（不保存密码）</label>
      <details><summary>SSH 端口和 robotd socket</summary><div class="stack live-options">
        <div class="field"><label for="live-port">SSH 端口</label><input name="port" id="live-port" type="number" min="1" max="65535" value="${live.port}" required></div>
        <div class="field"><label for="live-socket">robotd socket</label><input name="socket" id="live-socket" value="${live.socket}" required spellcheck="false"></div>
      </div></details>
      <button class="btn" id="live-retry-session" type="button" data-a="liveRetrySession" hidden>重试连接本机服务</button>
      <button class="btn main" type="submit" data-live-connect disabled>连接并读取状态</button>
    </form>${aboutNote}`;
}

function liveJointList() {
  return html`<div class="bodymap">${ZONES.map(zone => html`<section class="z-${zone.k}"><h2>${zone.label}</h2>${inZone(zone.k).map(joint => html`<button class="sv ${live.selected === joint.key ? 'hot' : ''} ${liveSaved(joint) ? 'cal' : ''}" data-j="${joint.key}" aria-label="${joint.label} ${joint.id}"><b>${joint.id}</b><span>${SHORT[joint.key]}</span><em data-live-position="${joint.key}">—</em></button>`)}</section>`)}</div>`;
}

function liveCheckPanel() {
  const joint = BY[live.selected];
  return html`<h1>检查舵机</h1><p class="say" id="live-count">等候总线反馈</p><div class="note warn"><strong>下一步进入舵机标定页</strong>若机器人当前处于 motion 运动模式，可在标定页一键先卸力并切换到 commissioning 标定模式。切换前请轻扶机身，或让机器人背部朝下躺平，并在头部下方垫好支撑。</div>${liveJointList()}
    ${joint ? html`<div class="scard"><h2>${joint.label} · ${joint.id} 号</h2><p class="hint" id="live-detail"></p><button class="mini" data-a="liveStep" data-k="pose">查看这颗关节的标定</button></div>` : html`<p class="hint">点模型或列表中的关节，查看电压、温度和零位。</p>`}
    <div class="spring"></div><button class="btn main" data-a="liveStep" data-k="pose">前往舵机标定</button>
    ${foot(html`<button class="link" data-a="liveRefresh" data-idle>刷新读数</button>`)}`;
}

function liveCapturePanel() {
  const joint = BY[live.selected];
  const bus = live.report?.bus;
  const commissioning = bus?.mode === 'commissioning';
  const torqueOff = liveTorqueOff();
  const fresh = liveFresh();
  const calibratedCount = J.filter(liveSaved).length;
  const groups = [['left','左腿 5 个',J.filter(j=>j.zone==='left')],['right','右腿 5 个',J.filter(j=>j.zone==='right')],['head','头部 5 个',J.filter(j=>j.zone==='head')],['all','全身 15 个',J]];
  const modeBlock = !commissioning
    ? html`<div class="note warn"><strong>当前 robotd 处于 motion 运动模式</strong>标定写入需要先切换到 commissioning 标定模式（会先全部卸力并重启 robotd 服务）。请先扶稳机身或背部朝下放平。</div>
      <div class="mode-actions">
        <button class="btn main" type="button" data-a="switchToCommissioning">切换到标定模式（先卸力并切换）</button>
      </div>`
    : !fresh
    ? html`<div class="note warn"><strong>已进入 commissioning 标定模式，正在等待总线实时反馈…</strong>${bus?.phase ? `当前阶段：${bus.phase}。` : ''}收到新鲜舵机读数并确认卸力后，下方标定按钮将自动解锁。</div>`
    : !torqueOff
    ? html`<div class="note warn"><strong>已进入 commissioning 标定模式，等待全部卸力确认</strong>如需手动触发卸力，请点击「停止并卸力」。</div>`
    : html`<div class="note good">已进入 commissioning 标定模式 · 已确认卸力 · 已标定 ${calibratedCount} / ${J.length} 颗。请把机器人背部朝下放平并在头部下方垫书本，对齐左侧 3D 零位参考图后标定。</div>`;
  let jointCard = html`<p class="hint">从上方或 3D 模型点选一颗关节。</p>`;
  if (joint) {
    const defaults = liveJointDefaults(joint);
    const draft = live.drafts.get(joint.key) || {};
    const directionValue = Number(draft.direction) || defaults.direction;
    const measuring = live.measure?.key === joint.key;
    const directionText = {measured: '本次实测', saved: '已保存标定', none: '还没测过'}[Number(draft.direction) ? 'manual' : defaults.source] || '手动填写';
    const angleValue = draft.angle != null ? draft.angle : defaults.angle_deg;
    const minValue = draft.min != null ? draft.min : defaults.min_deg;
    const maxValue = draft.max != null ? draft.max : defaults.max_deg;
    jointCard = html`<div class="scard"><h2>${joint.label} · ${joint.id} 号</h2><p class="hint" id="live-detail"></p>
      <div class="note ${directionValue ? '' : 'warn'}"><strong>方向 ${directionValue ? (directionValue > 0 ? '+1' : '−1') : '未知'}（${directionText}）</strong>${measuring
        ? html`按左侧模型上的箭头方向，把这颗关节掰动 10° 以上。${joint.key === 'mouth' ? '嘴往张开的方向掰。' : ''}<span id="live-measure"></span>`
        : directionValue ? '换过舵机或改过装法，请重新测一次。' : '标定前要先测方向。方向写反，上力后关节会往反方向转。'}</div>
      <button class="btn" type="button" data-a="${measuring ? 'liveMeasureCancel' : 'liveMeasure'}" ${measuring ? '' : 'data-live-write'}>${measuring ? '取消测方向' : directionValue ? '重新测方向' : '测方向'}</button>
      <p class="hint" id="live-precheck"></p>
      <form id="live-capture" class="stack">
        <p class="hint">把实物关节摆到左侧固定零位参考图的角度，确认机身已垫稳、舵机已卸力，然后点击标定。</p>
        <button class="btn main" type="submit" data-live-write>标定 ${joint.id} 号关节</button>
        <details class="adv-box"><summary>高级参数（方向 / 已知角度 / 限位 / 拆盘回中）</summary>
          <div class="adv-grid">
            <div class="field"><label for="live-dir">编码器递增时方向</label><select id="live-dir" name="direction">${directionValue ? '' : html`<option value="" selected>先测方向</option>`}<option value="-1" ${directionValue === -1 ? 'selected' : ''}>角度减少（−1）</option><option value="1" ${directionValue === 1 ? 'selected' : ''}>角度增加（+1）</option></select></div>
            <div class="field"><label for="live-angle">已知物理角度 (°)</label><input id="live-angle" name="angle" type="number" step="0.1" value="${angleValue}"></div>
            <div class="field"><label for="live-min">最小角度 (°)</label><input id="live-min" name="min" type="number" step="0.1" value="${minValue}"></div>
            <div class="field"><label for="live-max">最大角度 (°)</label><input id="live-max" name="max" type="number" step="0.1" value="${maxValue}"></div>
          </div>
          <p class="hint">编码器 counts 增大时若关节朝模型正向转动选 +1，反之选 −1；限位来源：${defaults.limits === 'saved' ? '已保存标定' : '模型参考'}。</p>
          <div class="adv-box">
            <label class="support-check"><input type="checkbox" name="unassembled">仅拆盘未装配时：确认已拆下舵盘并脱离骨架</label>
            <button class="btn" type="button" data-a="liveCenter" data-live-write>单颗回中 2048</button>
          </div>
        </details>
      </form></div>`;
  }
  const bottomActions = commissioning && calibratedCount === J.length
    ? html`<div class="mode-actions"><button class="btn" data-a="liveStep" data-k="imu">下一步 · 姿态传感器</button><button class="btn main" type="button" data-a="switchToMotion">切回运动模式（motion）</button>${liveCalibration()?.imu_mount_verified !== true ? html`<p class="hint">提示：切换到 motion 模式前，通常需在第 4 步完成 IMU 安装确认。</p>` : ''}</div>`
    : html`<button class="btn" data-a="liveStep" data-k="imu">下一步 · 姿态传感器</button>`;
  return html`<h1>舵机标定</h1><p class="say">在 commissioning 标定模式下卸力后，把机器人背部朝下放平并在头部下方垫书本或平整物体，让头部关节保持水平。左侧模型固定显示零位参考姿态，此页不跟随实时关节反馈。</p>${modeBlock}${liveJointList()}
    <section class="scard"><h2>批量标定</h2><p class="hint">把对应部位全部摆到左侧固定零位参考姿态后，选择一组一次标定。默认保留每颗舵机既有方向与限位，写入前会做单圈边界预检。</p><div class="row">${groups.map(([key,label,items])=>html`<button class="btn" type="button" data-a="liveCaptureGroup" data-group="${key}" data-group-label="${label}" data-live-write>${label}（${items.filter(liveSaved).length}/${items.length}）</button>`)}</div></section>
    ${jointCard}
    <section class="scard"><h2>备份与恢复</h2><p class="hint">每次写入前都会自动把机器人现有标定备份到这台电脑。</p><div class="row"><button class="btn" type="button" data-a="liveExport">导出当前标定</button><button class="btn" type="button" data-a="liveBackups" data-idle>从备份恢复</button></div></section>
    <p class="hint" id="live-ready"></p><div class="spring"></div>${bottomActions}`;
}

async function liveCaptureGroup(joints, label = '选中舵机', {skipConfirm = false, detail = ''} = {}) {
  if (!liveConnected() || liveLocked()) return;
  if (!liveMotorReady()) {
    live.error = '请先确认 robotd 已进入 commissioning，且收到实时反馈并确认已卸力后再标定。';
    liveUpdate();
    return;
  }
  if (!live.calibration) {
    await liveRefreshCalibration();
    if (!live.calibration) {
      live.error = '尚未读取到机器人现有标定配置，为避免覆盖原有方向与限位，请刷新后重试。';
      liveUpdate();
      return;
    }
  }
  const unknown = joints.filter(joint => !liveJointDefaults(joint).direction);
  if (unknown.length) {
    live.error = `还有 ${unknown.length} 颗没测过方向：${unknown.map(joint => joint.id).join('、')}。请逐颗点选，按「测方向」后再批量标定。`;
    live.notice = '';
    liveUpdate();
    return;
  }
  const payloads = [];
  const warnings = [];
  for (const joint of joints) {
    const row = liveServo(joint);
    const payload = liveCapturePayload(joint);
    const check = liveCheckCaptureWindow(joint, row?.position_raw, payload);
    if (!check.ok) {
      live.error = `${joint.id} 号（${joint.label || joint.key}）预检未通过：${check.reason}`;
      live.notice = '';
      liveUpdate();
      return;
    }
    if (check.level === 'warn') warnings.push(`${joint.id} 号：余量 ${check.margin} 格`);
    payloads.push(payload);
  }
  const runBatch = async () => {
    live.busy = true;
    live.error = '';
    live.notice = `正在通过 robotd 写入 ${label}…`;
    liveUpdate();
    try {
      const result = await liveApi('command-batch', {action:'capture-batch', supported:true, joints:payloads});
      if (result?.saved !== true || result?.count !== payloads.length)
        throw new Error('robotd 未确认整组标定写入');
      live.notice = `${label}（${payloads.length} 颗）标定已完成，正在回读确认。`;
    } catch (error) {
      live.error = error.message;
      live.notice = '';
    } finally {
      await Promise.all([liveRefresh(), liveRefreshCalibration()]);
      live.busy = false;
      liveUpdate();
    }
  };
  if (!skipConfirm && typeof dlg !== 'undefined' && dlg && typeof mount === 'function') {
    const targetDesc = detail || `${label}（${payloads.length} 个舵机）`;
    const warnText = warnings.length ? ` 注意边界余量偏小：${warnings.join('；')}。` : '';
    liveConfirm(
      `确认批量标定：${label}`,
      `请确认实物「${targetDesc}」与左侧图中的舵机摆放角度完全一致（机身已背部朝下放平、头部下方垫稳）。确认后将实施批量标定，写入前先备份现有标定，再逐颗写入并回读（保留每颗舵机的方向与限位）。${warnText}`,
      '确认并实施标定',
      runBatch,
    );
    return;
  }
  await runBatch();
}

function liveUnavailable(title, details, next) {
  return html`<h1>${title}</h1>${details}<div class="spring"></div><button class="btn main" data-a="liveSkip" data-k="${next}">跳过，继续</button>`;
}

function livePanel() {
  let body;
  const commissioning = live.report?.bus?.mode === 'commissioning';
  switch (live.step) {
    case 'connect': body = liveConnectionPanel(); break;
    case 'check': body = liveCheckPanel(); break;
    case 'pose': body = liveCapturePanel(); break;
    case 'imu': body = html`<h1>检查姿态传感器</h1><p class="say">将机身扶正，向前、向左轻倾，核对固件报告的重力方向。</p>${!commissioning ? html`<div class="note warn"><strong>当前处于运动模式</strong>核对 IMU 安装方向及保存确认，需先切换到 commissioning 标定模式。</div><button class="btn main" type="button" data-a="switchToCommissioning">切换到标定模式（commissioning）</button>` : ''}<pre class="live-data" id="live-imu">等候 IMU 反馈</pre>
      <form id="live-imu-form" class="stack"><label class="support-check"><input type="checkbox" name="confirmed" required>已撑稳机身、卸力，并按固件说明核对当前 IMU 安装方向</label><button class="btn main" type="submit" data-live-write>保存安装确认</button></form><p class="hint" id="live-ready"></p><div class="spring"></div><button class="btn" data-a="liveStep" data-k="sensors">下一步 · 摄像头与 ToF</button>`; break;
    case 'sensors': body = liveUnavailable('摄像头与 ToF', html`<section class="scard"><h2>摄像头</h2><p class="hint">本机后台尚未接入实机视频。</p></section><section class="scard"><h2>ToF 距离传感器</h2><p class="hint">本机后台尚未接入实机距离数据。</p></section>`, 'try'); break;
    case 'try': body = liveUnavailable('试站与局部修正', html`<p class="say">请使用固件自己的试站入口。在本机向导中，可以检查读数并重标有偏差的关节。</p><button class="btn" data-a="liveStep" data-k="pose">返回选择关节并重标</button><p class="hint">自动试站和角度微调试用尚未接入实机。</p>`, 'pad'); break;
    case 'pad': body = liveUnavailable('手柄', html`<p class="say">手柄配对由机器人固件处理。本机向导尚未接入配对和按键反馈。</p>`, 'done'); break;
    default: body = html`<h1>实机检查结果</h1><p class="say" id="live-results"></p><p class="hint">标定结果以机器人的回读为准。跳过的项目未进行实机验证。</p>${commissioning ? (J.every(liveSaved) && liveCalibration()?.imu_mount_verified === true ? html`<button class="btn main" type="button" data-a="switchToMotion">切回运动模式（motion）</button>` : html`<p class="hint">完成全部 15 颗舵机标定与 IMU 安装确认后，可在此一键切回 motion 运动模式。</p>`) : ''}<button class="btn" data-a="liveStep" data-k="check">查看舵机反馈</button><button class="btn" data-a="liveStep" data-k="pose">复查关节标定</button>`;
  }
  return html`<p id="live-message" class="note" role="status" hidden></p>${body}`;
}

function liveRenderRail() {
  const rail = $('rail');
  if (rail.firstElementChild?.firstElementChild?.dataset.a === 'liveStep') return;
  mount(rail, html`${STEP_KEYS.map((key, i) => html`<li><button class="rb" data-a="liveStep" data-k="${key}"><i aria-hidden="true"></i><span>${STEPS[i]}${OPTIONAL.has(key) ? html`<small>可选</small>` : ''}</span></button></li>`)}`);
}

function liveUpdateRail(online) {
  const rail = $('rail');
  if (!rail) return;
  const completed = {
    connect: liveConnected(),
    check: online === J.length,
    pose: J.every(liveSaved),
    imu: liveCalibration()?.imu_mount_verified === true,
  };
  STEP_KEYS.forEach((key, i) => {
    const item = rail.children[i], button = item.firstElementChild;
    const current = live.step === key, skipped = live.visited.has(key), done = completed[key];
    const state = current ? 'now' : done ? 'done' : skipped ? 'skipped' : '';
    if (item.className !== state) item.className = state;
    if (current && !button.hasAttribute('aria-current')) button.setAttribute('aria-current', 'step');
    if (!current && button.hasAttribute('aria-current')) button.removeAttribute('aria-current');
    const label = STEPS[i] + (skipped ? '，已跳过' : done ? '，已完成' : '');
    if (button.getAttribute('aria-label') !== label) button.setAttribute('aria-label', label);
    const marker = current ? String(i + 1) : done ? '✓' : skipped ? '−' : String(i + 1);
    if (button.firstElementChild.textContent !== marker) button.firstElementChild.textContent = marker;
  });
}

function liveUpdateStage(fresh = liveFresh()) {
  if (!R) return;
  const stageTag = $('stageTag');
  const hasImu = fresh && Boolean(liveImuGravity());
  const label = live.measure ? '按箭头方向掰动粉色关节'
    : live.step === 'pose'
    ? '3D 固定零位参考（不跟随实时反馈）'
    : fresh ? (hasImu ? '3D 实时关节 + IMU 姿态反馈' : '3D 实时关节反馈')
    : liveConnected() ? '3D 等待新鲜反馈' : '3D 关节参考';
  if (stageTag.textContent !== label) stageTag.textContent = label;
}

function liveUpdate() {
  if (!live.mode) return;
  const messageEl = $('live-message'), bus = live.report?.bus;
  if (!messageEl) return;
  const now = performance.now();
  live.panelDue = now + 250;
  const fresh = live.feedbackVisible = liveFresh(now);
  const error = !live.starting && (live.sessionFailed ? '无法连接本机后台。请确认中控启动器仍在运行，然后重试。' : live.error || live.feedbackError);
  const message = live.starting ? '正在连接本机后台…' : error || live.notice;
  messageEl.hidden = !message;
  messageEl.className = `note ${error ? 'bad' : ''}`;
  if (messageEl.textContent !== message) messageEl.textContent = message;
  liveRelaxUpdate();
  liveUpdateStage(fresh);
  const connected = liveConnected(), verified = connected && !live.feedbackError;
  const link = $('link');
  const label = verified ? '已连接'
    : connected ? '等待机器人响应' : live.hasConnected ? 'SSH 已断开' : '尚未连接机器人';
  const linkState = $('link-state'), linkDetail = $('link-detail');
  const mode = live.switchingTo === 'commissioning' ? '切换标定中…'
    : live.switchingTo === 'motion' ? '切换运动中…'
    : bus?.mode || '模式未知';
  const description = verified ? ` · ${live.target} · ${mode}` : '';
  if (linkState.textContent !== label) linkState.textContent = label;
  if (linkDetail.textContent !== description) linkDetail.textContent = description;
  const stageModeSwitch = $('stageModeSwitch');
  if (stageModeSwitch) {
    stageModeSwitch.hidden = !connected;
    const commBtn = $('stage-mode-commissioning');
    const motionBtn = $('stage-mode-motion');
    const switching = Boolean(live.switchingTo);
    const isComm = !switching && bus?.mode === 'commissioning';
    const isMotion = !switching && bus?.mode === 'motion';
    if (commBtn) {
      commBtn.textContent = live.switchingTo === 'commissioning' ? '切换标定中…' : '标定模式';
      commBtn.classList.toggle('active', isComm || live.switchingTo === 'commissioning');
      commBtn.setAttribute('aria-pressed', isComm ? 'true' : 'false');
      commBtn.disabled = !connected || isComm || liveLocked();
    }
    if (motionBtn) {
      motionBtn.textContent = live.switchingTo === 'motion' ? '切换运动中…' : '运动模式';
      motionBtn.classList.toggle('active-motion', isMotion || live.switchingTo === 'motion');
      motionBtn.setAttribute('aria-pressed', isMotion ? 'true' : 'false');
      motionBtn.disabled = !connected || isMotion || liveLocked();
    }
  }
  const connectionMode = $('live-connection-mode'), modeDetail = verified ? ` · ${mode}` : '';
  if (connectionMode && connectionMode.textContent !== modeDetail) connectionMode.textContent = modeDetail;
  link.classList.toggle('live-connected', verified);
  const connectionAction = $('live-connection-action');
  connectionAction.textContent = connected ? '断开' : live.sessionFailed ? '重试本机服务' : live.hasConnected ? '重连' : '登录';
  connectionAction.disabled = live.starting || liveLocked() || (connected && !live.token);
  $('mode-toggle').disabled = liveLocked();
  const form = $('live-connection');
  if (form) {
    const retry = $('live-retry-session');
    retry.hidden = !live.sessionFailed;
    retry.setAttribute('aria-disabled', String(live.starting));
    form.querySelector('[data-live-connect]').disabled = !live.token || live.starting || live.busy;
  }
  for (const button of document.querySelectorAll('[data-idle]')) button.disabled = liveLocked();
  for (const button of document.querySelectorAll('[data-live-write]')) {
    button.disabled = liveLocked() || !liveMotorReady();
  }
  const groupCounts = {
    left: J.filter(j => j.zone === 'left'),
    right: J.filter(j => j.zone === 'right'),
    head: J.filter(j => j.zone === 'head'),
    all: J,
  };
  for (const button of document.querySelectorAll('[data-group-label]')) {
    const items = groupCounts[button.dataset.group];
    if (items) button.textContent = `${button.dataset.groupLabel}（${items.filter(liveSaved).length}/${items.length}）`;
  }
  for (const element of document.querySelectorAll('[data-live-position]')) {
    const joint = BY[element.dataset.livePosition];
    const row = liveServo(joint, now);
    element.textContent = row ? row.position_raw : '—';
    const button = element.closest('button');
    button.classList.toggle('ok', Boolean(row));
    button.classList.toggle('cal', Boolean(liveSaved(joint)));
  }
  const online = J.filter(joint => liveServo(joint, now)).length;
  liveUpdateRail(online);
  const count = $('live-count');
  if (count) {
    count.textContent = !verified || !fresh ? '等待机器人响应，实时读数暂不可用。'
      : online ? `${online} / ${J.length} 颗有实时反馈 · 扭矩 ${liveTorqueLabel()}`
      : '主板已连接，暂无有效舵机反馈。请检查舵机供电、总线接线和固件运行状态。';
  }
  const detail = $('live-detail');
  if (detail && live.selected) {
    const joint = BY[live.selected], saved = liveSaved(joint), row = liveServo(joint, now);
    const savedLimits = saved && Number.isFinite(saved.min_rad) && Number.isFinite(saved.max_rad)
      ? ` · 限位 ${liveRound2(saved.min_rad * liveR2D)}°～${liveRound2(saved.max_rad * liveR2D)}°` : '';
    detail.textContent = `${row ? `位置 ${row.position_raw} · ${row.voltage_v ?? row.volts ?? '—'} V · ${row.temperature_c ?? '—'} °C` : '等候有效位置反馈'} · ${saved ? `已保存零位 ${saved.zero_raw} / 方向 ${saved.direction > 0 ? '+1' : '−1'}${savedLimits}` : '尚未回读到标定'}`;
  }
  const precheck = $('live-precheck');
  if (precheck && live.selected) {
    const joint = BY[live.selected], row = liveServo(joint, now);
    const formEl = $('live-capture');
    const overrides = formEl ? {
      direction: formEl.elements.direction?.value,
      angle: formEl.elements.angle?.value,
      min: formEl.elements.min?.value,
      max: formEl.elements.max?.value,
    } : null;
    const check = liveCheckCaptureWindow(joint, row?.position_raw, liveCapturePayload(joint, overrides));
    precheck.textContent = check.reason;
    precheck.className = `hint precheck-${check.level}`;
  }
  const measuring = $('live-measure');
  if (measuring) {
    const m = live.measure;
    measuring.textContent = m ? ` 已转 ${Math.abs(m.moved * 360 / 4096).toFixed(0)}°${m.other ? `。动的好像是 ${m.other.id} 号，请只掰 ${BY[m.key].id} 号` : ''}` : '';
  }
  const imu = $('live-imu');
  if (imu) {
    const data = fresh && (liveSample()?.imu || live.report?.bus?.imu);
    const quat = liveCalibration()?.imu_mount_quat;
    const quatLine = Array.isArray(quat) ? `\n已保存安装四元数：${quat.map(v => Number(v).toFixed(4)).join(', ')}` : '';
    const verifiedFlag = data?.mount_verified ?? liveCalibration()?.imu_mount_verified;
    const modeHint = bus?.mode === 'motion' ? '\n（当前处于 motion 运动模式；如需保存安装确认，请先切回标定模式）' : '';
    imu.textContent = data
      ? `IMU ${data.valid && data.ready ? '就绪' : '未就绪'} · 安装 ${verifiedFlag ? '已确认' : '待确认'}\n重力 XYZ：${data.gravity?.map(value => value.toFixed(3)).join(' / ') || '—'}${quatLine}${modeHint}`
      : bus?.mode === 'motion'
        ? `当前处于运动模式，等待 IMU 重力反馈…${quatLine}`
        : `等候有效 IMU 反馈${quatLine}`;
  }
  if ($('live-ready')) $('live-ready').textContent = liveMotorReady() ? '标定模式 · 已确认卸力' : bus?.mode === 'motion'
    ? '当前为 motion 运动模式，写入按钮已锁定。请先切换到 commissioning 标定模式并确认卸力。'
    : '写入需要新鲜反馈、commissioning 标定模式及已确认卸力。';
  if ($('live-results')) $('live-results').textContent = `${J.filter(liveSaved).length} / ${J.length} 颗关节已保存标定。IMU 安装${liveCalibration()?.imu_mount_verified ? '已确认' : '待确认'}。`;
}

function liveRender() {
  liveRenderRail();
  $('dock').hidden = true;
  mount($('panel'), livePanel());
  liveUpdate();
  updateScene();
}

async function liveDisconnect() {
  if (liveLocked()) return false;
  live.busy = true;
  liveUpdate();
  let done = false;
  try {
    await Promise.all([live.pendingRead, live.pendingCalibration]);
    liveWriteStore(STORAGE_KEYS.autologin, '0');
    const report = await liveApi('disconnect', {});
    live.epoch++;
    liveAccept(report);
    live.reconnectDue = Infinity;
    live.canReconnect = false;
    live.relaxState = null;
    live.notice = 'SSH 已断开。';
    live.error = '';
    done = true;
  } catch (error) {
    live.error = error.message;
  } finally {
    live.busy = false;
    if (live.mode) render();
  }
  return done;
}

function liveAdvanced() {
  liveDialog(html`<h2>实机诊断</h2><p>${live.report?.calibration_error || '最近一次 robotd 回读'}</p><pre class="live-data">${JSON.stringify(live.report || {}, null, 2)}</pre><div class="dlgbtns"><span></span><button class="btn main" id="closeDlg">关闭</button></div>`);
  dlg.className = '';
}

// 所有实机弹窗都带卸力按钮：弹窗打开时，页面上的按钮点不到。
function liveDialogEstop() {
  if (!liveConnected() && !live.canReconnect) return;
  const button = document.createElement('button');
  Object.assign(button, {type: 'button', className: 'estop inline', textContent: '停止并卸力'});
  button.dataset.a = 'liveRelax';
  dlg.append(button);
}

function liveDialog(body) {
  dlg.className = 'small';
  mount(dlg, body);
  liveDialogEstop();
  if (!dlg.open) dlg.showModal();
  if ($('closeDlg')) $('closeDlg').onclick = () => dlg.close();
}

function liveConfirm(title, details, label, onConfirm) {
  liveDialog(html`<h2>${title}</h2><p>${details}</p><div class="dlgbtns"><button class="btn" id="closeDlg">取消</button><button class="btn main" id="confirmLive">${label}</button></div>`);
  $('confirmLive').onclick = () => { dlg.close(); onConfirm(); };
}

// 断开前说明舵机状态；进入演示也走这里，演示里不保留实机连接。
function liveAskDisconnect(then = () => {}) {
  const go = async () => { if (await liveDisconnect()) then(); };
  if (liveFresh() && liveTorqueOff()) { go(); return; }
  liveDialog(html`<h2>断开前先确认舵机</h2><p>舵机${liveFresh() && liveTorqueLabel() === '已上力' ? '仍在上力' : '状态未确认'}。断开后，这里就不能再让它卸力。</p>
    <div class="dlgbtns"><button class="btn" id="closeDlg">取消</button><button class="btn" id="confirmLive">保持现状，直接断开</button></div>`);
  $('confirmLive').onclick = () => { dlg.close(); go(); };
}

// 已标定的关节很可能装在机器人上，回中要额外输入编号。
function liveAskCenter(joint) {
  const send = ack => liveOperate({action: 'center-one', id: joint.id, supported: true, unassembled: true, ...ack}, 'robotd 已完成回中。');
  const saved = liveSaved(joint);
  if (!saved) {
    liveConfirm(`回中 ${joint.id} 号舵机`, '此操作会让选中的未装配舵机在 2 秒内转到 2048。', '确认回中', () => send({}));
    return;
  }
  const raw = liveServo(joint)?.position_raw;
  const turn = Number.isInteger(raw) ? `会转动约 ${Math.abs((2048 - raw) * 360 / 4096).toFixed(0)}°，` : '';
  liveDialog(html`<h2>${joint.id} 号已经标定过</h2><p>它很可能装在机器人上。回中${turn}可能夹手或损坏结构。只有确实拆下舵盘、脱离骨架时才继续。</p>
    <form id="live-center-form" class="stack"><div class="field"><label for="live-center-id">输入编号 ${joint.id} 确认</label><input id="live-center-id" name="ident" inputmode="numeric" autocomplete="off" required></div>
    <div class="dlgbtns"><button class="btn" type="button" id="closeDlg">取消</button><button class="btn" type="submit">仍要回中</button></div></form>`);
  $('live-center-form').onsubmit = event => {
    event.preventDefault();
    const typed = event.target.elements.ident.value.trim();
    dlg.close();
    if (typed === String(joint.id)) { send({calibrated_ack: joint.id}); return; }
    live.error = '编号不一致，没有执行回中。';
    liveUpdate();
  };
}

function liveExport() {
  const calibration = liveCalibration();
  if (!calibration) {
    live.error = '还没读到机器人上的标定，暂时不能导出。';
    liveUpdate();
    return;
  }
  const url = URL.createObjectURL(new Blob([JSON.stringify({calibration}, null, 2)], {type: 'application/json'}));
  const link = document.createElement('a');
  link.href = url;
  link.download = `microduck-calibration-${new Date().toISOString().slice(0, 10)}.json`;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

async function liveBackups() {
  let backups;
  try {
    ({backups} = await liveApi('backups', {}));
  } catch (error) {
    live.error = error.message;
    liveUpdate();
    return;
  }
  liveDialog(html`<h2>从备份恢复</h2>${backups.length ? html`<p>先把机器人各关节放在零位附近并保持不动。恢复会逐颗写入，并和备份核对。IMU 安装确认不在恢复范围内。</p>
    <div class="stack backup-list">${backups.slice(0, 20).map(item => html`<button class="btn" type="button" data-backup="${item.name}">${new Date(item.saved_at * 1000).toLocaleString()} · ${item.calibrated} 颗</button>`)}</div>`
    : html`<p>这台机器人还没有备份。第一次覆盖标定时会自动生成。</p>`}
    <div class="dlgbtns"><span></span><button class="btn" id="closeDlg">关闭</button></div>`);
  for (const button of dlg.querySelectorAll('[data-backup]')) {
    button.onclick = () => { dlg.close(); liveRestore(button.dataset.backup); };
  }
}

async function liveRestore(name) {
  if (liveLocked()) return;
  if (!liveMotorReady()) {
    live.error = '恢复前请先切到标定模式并确认卸力。';
    liveUpdate();
    return;
  }
  live.busy = true;
  live.error = '';
  live.notice = '正在从备份恢复，请不要碰机器人…';
  liveUpdate();
  try {
    live.notice = (await liveApi('restore', {name, supported: true})).message;
    live.directions.clear();
  } catch (error) {
    live.error = error.message;
    live.notice = '';
  } finally {
    await Promise.all([liveRefresh(), liveRefreshCalibration()]);
    live.busy = false;
    render();
  }
}

async function liveRetrySession(button) {
  const focused = document.activeElement === button;
  await liveStart();
  if (focused && live.mode && [button, document.body].includes(document.activeElement)) {
    (live.sessionFailed ? button : $('live-target'))?.focus();
  }
}

function liveHandleClick(button) {
  switch (button?.dataset.a) {
    case 'liveStep': liveStep(button.dataset.k); break;
    case 'liveSkip': live.visited.add(live.step); liveStep(button.dataset.k); break;
    case 'enterServoCalibration':
    case 'switchToCommissioning':
      if (!liveConnected()) {
        live.error = '请先连接机器人。';
        liveUpdate();
        break;
      }
      if (liveLocked() || live.report?.bus?.mode === 'commissioning') break;
      liveConfirm('切换到 commissioning 标定模式', '机器人必须已经停稳。请扶住机身或背部朝下放平，切换过程中会断开舵机的力，并重启 robotd（约 5–15 秒）。', '已扶稳，开始切换',
        () => liveSwitchMode('commissioning'));
      break;
    case 'switchToMotion':
      if (!liveConnected()) {
        live.error = '请先连接机器人。';
        liveUpdate();
        break;
      }
      if (liveLocked() || live.report?.bus?.mode === 'motion') break;
      liveConfirm('切换到 motion 运动模式', '确认全部关节和 IMU 已核验无误。切换会校验标定并重启 robotd 进入运动模式，不会自动站起。', '确认切到运动模式',
        () => liveSwitchMode('motion'));
      break;
    case 'liveCaptureGroup': {
      const groups = {
        left: ['左腿 5 个舵机', J.filter(j => j.zone === 'left'), '左腿 5 个舵机（20 转向、21 侧摆、22 前后、23 膝、24 踝）'],
        right: ['右腿 5 个舵机', J.filter(j => j.zone === 'right'), '右腿 5 个舵机（10 转向、11 侧摆、12 前后、13 膝、14 踝）'],
        head: ['头部 5 个舵机', J.filter(j => j.zone === 'head'), '头部 5 个舵机（30 脖子、31 点头、32 转头、33 歪头、34 嘴）'],
        all: ['全身 15 个舵机', J, '全身 15 个舵机（左腿 5 个、右腿 5 个、头部 5 个）'],
      };
      const entry = groups[button.dataset.group];
      if (entry && entry[1].length) liveCaptureGroup(entry[1], entry[0], {detail: entry[2]});
      break;
    }
    case 'liveRelax':
      liveRelax();
      break;
    case 'liveMeasure': if (BY[live.selected]) liveMeasureStart(BY[live.selected]); break;
    case 'liveMeasureCancel': live.measure = null; render(); break;
    case 'liveExport': liveExport(); break;
    case 'liveBackups': liveBackups(); break;
    case 'liveRetrySession':
      liveRetrySession(button);
      break;
    case 'liveConnectionAction':
      if (liveConnected()) {
        liveAskDisconnect();
      } else if (live.sessionFailed) {
        liveRetrySession(button);
      } else if (live.canReconnect) {
        live.reconnectTries = 0;
        liveReconnect();
      } else {
        if (live.step !== 'connect') liveStep('connect');
        ($('live-target')?.value ? $('live-password') : $('live-target'))?.focus();
      }
      break;
    case 'liveRefresh': liveRefresh(); break;
    case 'liveCenter': {
      const form = $('live-capture'), joint = BY[live.selected];
      if (!joint || !form) break;
      if (!liveMotorReady()) {
        live.error = '请先确认已进入 commissioning 标定模式且已卸力。';
        liveUpdate();
        break;
      }
      if (!form.elements.unassembled?.checked) {
        live.error = '转到中位 2048 前，请先勾选确认舵机已拆下舵盘并脱离骨架。';
        liveUpdate();
        break;
      }
      liveAskCenter(joint);
      break;
    }
    case 'adv': liveAdvanced(); break;
    case 'about': openAbout(); break;
  }
}

function liveHandleSubmit(event) {
  if (!live.mode) return;
  event.preventDefault();
  const form = event.target;
  if (form.id === 'live-connection') {
    liveConnect(form);
  } else if (form.id === 'live-capture') {
    const joint = BY[live.selected];
    if (!joint) return;
    if (!liveMotorReady()) {
      live.error = '请先确认 robotd 已进入 commissioning，且右侧状态显示已卸力后再标定。';
      liveUpdate();
      return;
    }
    const payload = liveCapturePayload(joint, {
      direction: form.elements.direction?.value,
      angle: form.elements.angle?.value,
      min: form.elements.min?.value,
      max: form.elements.max?.value,
    });
    const row = liveServo(joint);
    const check = liveCheckCaptureWindow(joint, row?.position_raw, payload);
    if (!check.ok) {
      live.error = `${joint.id} 号预检未通过：${check.reason}`;
      live.notice = '';
      liveUpdate();
      return;
    }
    const executeCapture = () => liveOperate(payload, `${joint.id} 号（${joint.label}）标定已写入（零位 ${check.zeroRaw}），正在回读确认。`);
    if (typeof dlg !== 'undefined' && dlg && typeof mount === 'function') {
      const warnText = check.level === 'warn' ? ` ${check.reason}。` : '';
      liveConfirm(
        `确认标定单颗舵机：${joint.id} 号（${joint.label}）`,
        `请确认实物「${joint.id} 号 · ${joint.label}」与左侧图中的舵机摆放角度完全一致（机身已背部朝下放平、头部下方垫稳）。点击确认后将实施标定（将保存零位 ${check.zeroRaw} · 方向 ${payload.direction > 0 ? '+1' : '−1'} · 限位 ${payload.min_deg}°～${payload.max_deg}°）。${warnText}`,
        `确认并标定 ${joint.id} 号`,
        executeCapture,
      );
      return;
    }
    executeCapture();
  } else if (form.id === 'live-imu-form' && liveMotorReady()) {
    liveOperate({action:'verify-imu', supported:true, confirmed:form.elements.confirmed.checked}, 'IMU 安装确认已保存。');
  }
}

function liveToggle() {
  if (liveLocked()) return;
  if (!live.mode && isBusy()) return;
  if (!live.mode && tuneDirty()) {
    confirmLeave(() => { discardTune(); liveToggle(); });
    return;
  }
  if (live.mode && liveConnected()) {
    liveAskDisconnect(liveToggle);
    return;
  }
  live.reconnectDue = Infinity;
  live.mode = !live.mode;
  if (live.mode && S.pad.sub === 'search') {
    clearTimeout(padTimer);
    S.pad.sub = 'ready';
  }
  const stageModeSwitch = $('stageModeSwitch');
  if (stageModeSwitch && !live.mode) stageModeSwitch.hidden = true;
  const password = $('live-password');
  if (password) password.value = '';
  liveRelaxUpdate();
  render();
  if (live.mode && liveConnected()) {
    liveRefresh();
    liveRefreshCalibration();
  }
}
