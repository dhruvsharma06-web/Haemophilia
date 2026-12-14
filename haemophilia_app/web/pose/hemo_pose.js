// Browser pose engine for the patient web app. Replaces the Android native
// bridge (LocalPoseBridge.kt) on web: owns the camera stream and a self-hosted
// MediaPipe PoseLandmarker, and emits payloads in the Android detect() shape.
//
// Contract: .claude/work/PLAN.md C1-C4. The Dart side calls window.hemoPose
// through dart:js_interop. All assets load from this origin only.
// MediaPipe is loaded on first init() so pages that never track a pose (the
// admin portal shares this index.html) only fetch this small module.
let FilesetResolver;
let PoseLandmarker;
async function loadVision() {
  if (PoseLandmarker) return;
  const vision = await import('./mediapipe/vision_bundle.mjs');
  FilesetResolver = vision.FilesetResolver;
  PoseLandmarker = vision.PoseLandmarker;
}

const MODEL_FULL = 'pose_landmarker_full.task';
const MODEL_LITE = 'pose_landmarker_lite.task';

// Same skeleton edges as LocalPoseBridge.kt reviewImage.
const REVIEW_EDGES = [
  [11, 12], [11, 13], [13, 15], [12, 14], [14, 16],
  [11, 23], [12, 24], [23, 24], [23, 25], [25, 27],
  [24, 26], [26, 28], [27, 29], [28, 30],
];

const s = {
  root: null,
  video: null,
  stream: null,
  front: true,
  opts: null,
  landmarker: null,
  mode: 'VIDEO',            // 'VIDEO' | 'IMAGE'
  modelFile: MODEL_LITE,
  delegate: 'GPU',
  fileset: null,
  modelBase: '',
  loading: null,            // promise while (re)creating the landmarker
  fallbackTried: false,
  width: 0,
  height: 0,
  running: false,
  busy: false,
  onPose: null,
  minInterval: 66,
  lastRun: 0,
  lastVideoTime: -1,
  frameHandle: null,
  frameIsVideoCb: false,
  lastTimestamp: 0,
  preferredRotation: 0,
  lastSearch: 0,            // 0 = never searched (same sentinel as Android)
  lastLandmarks: [],
  frameCanvas: null,        // copy of the last analysed upright frame
  rotCanvas: null,
  hasFrame: false,
  wakeSentinel: null,
  wakeWanted: false,
  visibilityHandler: null,
  disposed: false,
  gen: 0,                   // session generation: bumped by init() and teardown()
  lmGen: 0,                 // landmarker generation: also bumped by reset()/swapToCpu()
  onError: null,
  errorFired: false,
  reopening: false,
  holder: null,             // off-screen parent used while init() runs detached
  camVisibilityHandler: null,
};

const CAMERA_CONSTRAINTS = {
  video: { facingMode: 'user', width: { ideal: 640 }, height: { ideal: 480 } },
  audio: false,
};
const CAMERA_START_TIMEOUT_MS = 10000;

// True when the async step that captured (gen, lg) has been superseded by a
// later init()/reset()/dispose() and must not touch shared state.
function stale(gen, lg) {
  return gen !== s.gen || (lg !== undefined && lg !== s.lmGen) || s.disposed;
}

function aborted() {
  return fail('Aborted', 'Superseded by a newer init() or dispose().');
}

function closeLandmarker(lm) {
  try { lm && lm.close(); } catch (_) { /* ignore */ }
}

function stopStream(stream) {
  if (!stream) return;
  for (const t of stream.getTracks()) {
    try { t.stop(); } catch (_) { /* ignore */ }
  }
}

// Reports an unrecoverable runtime failure at most once per start().
function fireError(name) {
  if (s.errorFired || !s.onError) return;
  s.errorFired = true;
  try { s.onError(name); } catch (e) { console.error('hemoPose: onError threw', e); }
}

function fail(name, message, cause) {
  const e = new Error(message || name);
  e.name = name;
  if (cause) e.cause = cause;
  return e;
}

function ensureView() {
  if (s.root) return s.root;
  const root = document.createElement('div');
  root.style.cssText =
    'width:100%;height:100%;position:relative;overflow:hidden;background:#000;';
  const video = document.createElement('video');
  video.setAttribute('playsinline', '');
  video.setAttribute('webkit-playsinline', '');
  video.setAttribute('muted', '');
  video.setAttribute('autoplay', '');
  video.playsInline = true;
  video.muted = true;
  video.autoplay = true;
  video.disablePictureInPicture = true;
  video.style.cssText =
    'width:100%;height:100%;object-fit:contain;display:block;pointer-events:none;';
  root.appendChild(video);
  // Browsers pause a <video> whenever it is detached from the document, and
  // Flutter detaches this element while it moves it into its platform view
  // (often after start()). Without this the preview stays blank and no frames
  // are analysed.
  video.addEventListener('pause', () => keepPlaying(video));
  s.root = root;
  s.video = video;
  return root;
}

// Restarts a camera video that paused while the camera is still in use, once
// it is back in the document. Gives up after ~10 s or when torn down.
function keepPlaying(video, tries = 0) {
  if (s.disposed || video !== s.video || !s.stream || !video.paused) return;
  if (tries > 100) return;
  if (video.isConnected && document.visibilityState === 'visible') {
    try {
      const p = video.play();
      if (p && p.catch) p.catch(() => { /* retried below */ });
    } catch (_) { /* retried below */ }
  }
  setTimeout(() => keepPlaying(video, tries + 1), 100);
}

function resolveBase(assetBase) {
  const base = assetBase
    ? new URL(assetBase.endsWith('/') ? assetBase : assetBase + '/', document.baseURI)
    : new URL('./', import.meta.url);
  if (base.origin !== location.origin) {
    throw fail('ModelLoadFailed', 'Pose assets must be served from the same origin.');
  }
  return base.href;
}

function mapCameraError(e) {
  switch (e && e.name) {
    case 'NotAllowedError':
    case 'SecurityError':
    case 'PermissionDeniedError':
      return fail('CameraDenied', 'Camera permission was denied.', e);
    case 'TypeError':
      return fail('Unsupported', 'Camera access is not supported here.', e);
    default:
      return fail('CameraUnavailable', (e && e.message) || 'Camera unavailable.', e);
  }
}

function pickModel(o) {
  // C3 table. temporal first, then world-only, then sideways, then default.
  if (o.temporalPose) return { file: MODEL_FULL, mode: 'VIDEO' };
  if (o.worldPose) return { file: MODEL_LITE, mode: 'IMAGE' };
  if (o.sideways) return { file: MODEL_LITE, mode: 'IMAGE' };
  return { file: MODEL_LITE, mode: 'VIDEO' };
}

async function createLandmarker(delegate) {
  return PoseLandmarker.createFromOptions(s.fileset, {
    baseOptions: { modelAssetPath: s.modelBase + s.modelFile, delegate },
    runningMode: s.mode,
    numPoses: 1,
  });
}

async function loadLandmarker(gen) {
  const lg = s.lmGen;
  let lm = null;
  let delegate = 'GPU';
  let fellBack = false;
  try {
    lm = await createLandmarker('GPU');
  } catch (gpuError) {
    if (stale(gen, lg)) throw aborted();
    try {
      lm = await createLandmarker('CPU');
      delegate = 'CPU';
      fellBack = true;
    } catch (cpuError) {
      if (stale(gen, lg)) throw aborted();
      throw fail('ModelLoadFailed', 'Could not load the pose model.', cpuError);
    }
  }
  if (stale(gen, lg)) {
    closeLandmarker(lm);
    throw aborted();
  }
  s.landmarker = lm;
  s.delegate = delegate;
  if (fellBack) s.fallbackTried = true;
  s.lastTimestamp = 0;
}

async function swapToCpu() {
  if (s.fallbackTried || s.disposed) return;
  s.fallbackTried = true;
  const old = s.landmarker;
  s.landmarker = null;
  closeLandmarker(old);
  const gen = s.gen;
  const lg = ++s.lmGen;
  const p = (async () => {
    let lm = null;
    try {
      lm = await createLandmarker('CPU');
    } catch (e) {
      console.error('hemoPose: CPU fallback failed', e);
    }
    if (s.loading === p) s.loading = null;
    if (stale(gen, lg)) { closeLandmarker(lm); return; }
    if (lm) {
      s.landmarker = lm;
      s.delegate = 'CPU';
      s.lastTimestamp = 0;
    } else {
      fireError('ModelLoadFailed');
      stop();
    }
  })();
  s.loading = p;
}

// ---- Math ported from the Android bridge ---------------------------------

// PoseCoordinates.kt: inverse of a clockwise image rotation.
function cameraCoordinates(x, y, rotation) {
  if (rotation === 90) return [y, 1 - x];
  if (rotation === 270) return [1 - y, x];
  return [x, y];
}

// LocalPoseBridge.kt quality(): per side, 0 if any point is outside [0,1] or
// any adjacent pair is closer than 12 px; otherwise the minimum visibility.
function quality(p, outW, outH) {
  const side = (ids) => {
    for (const i of ids) {
      const q = p[i];
      if (!(q.x >= 0 && q.x <= 1) || !(q.y >= 0 && q.y <= 1)) return 0;
    }
    for (let k = 0; k < ids.length - 1; k++) {
      const a = p[ids[k]];
      const b = p[ids[k + 1]];
      const dx = (a.x - b.x) * outW;
      const dy = (a.y - b.y) * outH;
      if (Math.hypot(dx, dy) < 12) return 0;
    }
    return Math.min(...ids.map((i) => p[i].visibility));
  };
  return Math.max(side([11, 23, 25, 27]), side([12, 24, 26, 28]));
}

function imagePoints(result, extra) {
  const pose = result && result.landmarks && result.landmarks[0];
  if (!pose || pose.length < 33) return null;
  const out = [];
  for (let i = 0; i < 33; i++) {
    const p = pose[i];
    const [x, y] = cameraCoordinates(p.x, p.y, extra);
    const point = { x, y, z: p.z || 0, visibility: p.visibility ?? 0 };
    if (p.presence !== undefined && p.presence !== null) point.presence = p.presence;
    out.push(point);
  }
  return out;
}

// World landmarks are metres and deliberately not rotated (see Android).
function worldPoints(result) {
  const pose = result && result.worldLandmarks && result.worldLandmarks[0];
  const image = result && result.landmarks && result.landmarks[0];
  if (!pose || pose.length < 33) return [];
  const out = [];
  for (let i = 0; i < 33; i++) {
    const p = pose[i];
    const img = image && image[i];
    const point = {
      x: p.x, y: p.y, z: p.z,
      visibility: p.visibility ?? (img && img.visibility) ?? 0,
    };
    const presence = p.presence ?? (img && img.presence);
    if (presence !== undefined && presence !== null) point.presence = presence;
    out.push(point);
  }
  return out;
}

// ---- Detection ------------------------------------------------------------

function copyFrame() {
  const w = s.video.videoWidth;
  const h = s.video.videoHeight;
  if (!s.frameCanvas) s.frameCanvas = document.createElement('canvas');
  if (s.frameCanvas.width !== w) s.frameCanvas.width = w;
  if (s.frameCanvas.height !== h) s.frameCanvas.height = h;
  s.frameCanvas.getContext('2d').drawImage(s.video, 0, 0, w, h);
  s.hasFrame = true;
}

// Draws the upright frame rotated clockwise by `extra` degrees (90 or 270).
function rotatedSource(extra) {
  const w = s.width;
  const h = s.height;
  if (!s.rotCanvas) s.rotCanvas = document.createElement('canvas');
  const c = s.rotCanvas;
  if (c.width !== h) c.width = h;
  if (c.height !== w) c.height = w;
  const ctx = c.getContext('2d');
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.clearRect(0, 0, c.width, c.height);
  if (extra === 90) {
    ctx.translate(h, 0);
    ctx.rotate(Math.PI / 2);
  } else {
    ctx.translate(0, w);
    ctx.rotate(-Math.PI / 2);
  }
  ctx.drawImage(s.frameCanvas, 0, 0);
  return c;
}

function detectOnce(extra) {
  const lm = s.landmarker;
  if (s.mode === 'VIDEO') {
    s.lastTimestamp = Math.max(Math.floor(performance.now()), s.lastTimestamp + 1);
    // Analyse the upright frame copy made by copyFrame(), as IMAGE mode does,
    // so detection always sees the exact frame snapshot/reviewImage report.
    return lm.detectForVideo(s.frameCanvas, s.lastTimestamp);
  }
  const source = extra === 0 ? s.frameCanvas : rotatedSource(extra);
  return lm.detect(source);
}

function buildPayload(points, rotation, score, world) {
  const payload = {
    landmarks: points || [],
    width: s.width,
    height: s.height,
    poseRotation: rotation,
    trackingQuality: score,
  };
  if (s.opts.worldPose) {
    payload.world_landmarks = world || [];
    payload.angle_source = 'pose_world_landmarks';
  }
  payload.pose_model = s.modelFile === MODEL_FULL
    ? 'web_pose_landmarker_full_v1' : 'web_pose_landmarker_lite_v1';
  payload.pose_mode = s.mode;
  return payload;
}

function analyse() {
  const w = s.width;
  const h = s.height;
  copyFrame();

  if (s.opts.worldPose) {
    const result = detectOnce(0);
    const pts = imagePoints(result, 0);
    if (!pts) {
      s.lastLandmarks = [];
      return buildPayload([], 0, 0, []);
    }
    s.lastLandmarks = pts;
    return buildPayload(pts, 0, quality(pts, w, h), worldPoints(result));
  }

  const allowSideways = !!s.opts.sideways;
  const primary = allowSideways ? s.preferredRotation : 0;
  const first = imagePoints(detectOnce(primary), primary);
  const firstQuality = first ? quality(first, w, h) : 0;
  let best = first;
  let bestRotation = primary;
  let bestQuality = firstQuality;

  const now = performance.now();
  const search = allowSideways &&
    (s.lastSearch === 0 || (firstQuality < 0.45 && now - s.lastSearch > 2000));
  if (search) {
    s.lastSearch = now;
    for (const extra of [0, 90, 270].filter((r) => r !== primary)) {
      let pts = null;
      try { pts = imagePoints(detectOnce(extra), extra); } catch (_) { pts = null; }
      const score = pts ? quality(pts, w, h) : 0;
      if (pts && score > bestQuality + 0.05) {
        best = pts; bestRotation = extra; bestQuality = score;
      }
    }
  }
  if (allowSideways) s.preferredRotation = bestRotation;
  s.lastLandmarks = best || [];
  return buildPayload(best || [], bestRotation, best ? bestQuality : 0, null);
}

function frameReady() {
  const v = s.video;
  return v && v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0;
}

function onFrame() {
  s.frameHandle = null;
  if (!s.running || s.disposed) return;
  schedule();
  const now = performance.now();
  if (s.busy || s.loading || s.reopening || !s.landmarker || !frameReady()) return;
  if (now - s.lastRun < s.minInterval) return;
  if (!s.frameIsVideoCb && s.video.currentTime === s.lastVideoTime) return;
  s.lastVideoTime = s.video.currentTime;
  s.lastRun = now;
  s.busy = true;
  let json = null;
  try {
    s.width = s.video.videoWidth;
    s.height = s.video.videoHeight;
    json = JSON.stringify(analyse());
  } catch (e) {
    console.error('hemoPose: detection failed', e);
    if (s.delegate === 'GPU') swapToCpu();
  } finally {
    s.busy = false;
  }
  if (json && s.running && s.onPose) {
    try { s.onPose(json); } catch (e) { console.error('hemoPose: onPose threw', e); }
  }
}

function schedule() {
  if (!s.running || s.frameHandle !== null) return;
  if (s.video && typeof s.video.requestVideoFrameCallback === 'function') {
    s.frameIsVideoCb = true;
    s.frameHandle = s.video.requestVideoFrameCallback(onFrame);
  } else {
    s.frameIsVideoCb = false;
    s.frameHandle = requestAnimationFrame(onFrame);
  }
}

function cancelSchedule() {
  if (s.frameHandle === null) return;
  try {
    if (s.frameIsVideoCb) s.video.cancelVideoFrameCallback(s.frameHandle);
    else cancelAnimationFrame(s.frameHandle);
  } catch (_) { /* ignore */ }
  s.frameHandle = null;
}

// ---- Image export ----------------------------------------------------------

function toJpeg(canvas, quality01) {
  return new Promise((resolve) => {
    canvas.toBlob(async (blob) => {
      if (!blob) { resolve(null); return; }
      try { resolve(new Uint8Array(await blob.arrayBuffer())); } catch (_) { resolve(null); }
    }, 'image/jpeg', quality01);
  });
}

async function snapshot(maxSide) {
  if (!s.hasFrame || !s.frameCanvas) return null;
  const limit = Math.min(1280, Math.max(160, Math.round(maxSide || 640)));
  const src = s.frameCanvas;
  const scale = Math.min(1, limit / Math.max(src.width, src.height));
  const out = document.createElement('canvas');
  out.width = Math.max(1, Math.floor(src.width * scale));
  out.height = Math.max(1, Math.floor(src.height * scale));
  out.getContext('2d').drawImage(src, 0, 0, out.width, out.height);
  return toJpeg(out, 0.8);
}

async function reviewImage() {
  const marks = s.lastLandmarks;
  if (!s.hasFrame || !s.frameCanvas || !marks || marks.length < 33) return null;
  const src = s.frameCanvas;
  const out = document.createElement('canvas');
  out.width = src.width;
  out.height = src.height;
  const ctx = out.getContext('2d');
  ctx.drawImage(src, 0, 0);
  ctx.strokeStyle = 'rgb(230,65,70)';
  ctx.fillStyle = 'rgb(230,65,70)';
  ctx.lineWidth = 3;
  for (const [a, b] of REVIEW_EDGES) {
    const p = marks[a];
    const q = marks[b];
    if (p.visibility >= 0.5 && q.visibility >= 0.5) {
      ctx.beginPath();
      ctx.moveTo(p.x * out.width, p.y * out.height);
      ctx.lineTo(q.x * out.width, q.y * out.height);
      ctx.stroke();
    }
  }
  for (const p of marks) {
    if (p.visibility >= 0.5) {
      ctx.beginPath();
      ctx.arc(p.x * out.width, p.y * out.height, 4, 0, Math.PI * 2);
      ctx.fill();
    }
  }
  return toJpeg(out, 0.75);
}

// ---- Wake lock ---------------------------------------------------------------

async function acquireWake() {
  if (!s.wakeWanted || s.wakeSentinel || document.visibilityState !== 'visible') return;
  try {
    const sentinel = await navigator.wakeLock.request('screen');
    if (!s.wakeWanted || s.disposed) { await sentinel.release(); return; }
    s.wakeSentinel = sentinel;
    sentinel.addEventListener('release', () => {
      if (s.wakeSentinel === sentinel) s.wakeSentinel = null;
    });
  } catch (_) { /* unsupported or refused: silently no-op */ }
}

async function wakeLock(enabled) {
  s.wakeWanted = !!enabled;
  if (!('wakeLock' in navigator)) return;
  if (!s.visibilityHandler) {
    s.visibilityHandler = () => { if (s.wakeWanted) acquireWake(); };
    document.addEventListener('visibilitychange', s.visibilityHandler);
  }
  if (s.wakeWanted) {
    await acquireWake();
  } else if (s.wakeSentinel) {
    const sentinel = s.wakeSentinel;
    s.wakeSentinel = null;
    try { await sentinel.release(); } catch (_) { /* ignore */ }
  }
}

// ---- Public API --------------------------------------------------------------

function stopTracks() {
  if (s.stream) {
    stopStream(s.stream);
    s.stream = null;
  }
  if (s.video) {
    try { s.video.pause(); } catch (_) { /* ignore */ }
    s.video.srcObject = null;
  }
}

// While init() runs the view is not yet in the document (Flutter attaches it
// after init resolves). A detached <video> may never load on iOS, so park the
// root off-screen in document.body until Flutter re-parents it.
function parkIfDetached() {
  if (!s.root || s.root.isConnected) return;
  if (!s.holder) {
    const holder = document.createElement('div');
    holder.setAttribute('aria-hidden', 'true');
    holder.style.cssText =
      'position:fixed;left:-10000px;top:0;width:160px;height:120px;' +
      'overflow:hidden;pointer-events:none;';
    s.holder = holder;
  }
  s.holder.appendChild(s.root);
  if (!s.holder.isConnected) document.body.appendChild(s.holder);
}

function removeHolder() {
  if (s.holder) {
    if (s.holder.parentNode) s.holder.parentNode.removeChild(s.holder);
    s.holder = null;
  }
}

// Waits for metadata and play(), rejecting with CameraUnavailable after 10 s.
async function startVideo(video) {
  const ac = new AbortController();
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(
      () => reject(fail('CameraUnavailable', 'The camera did not start in time.')),
      CAMERA_START_TIMEOUT_MS);
  });
  const ready = (async () => {
    if (!(video.readyState >= 1 && video.videoWidth > 0)) {
      await new Promise((resolve, reject) => {
        video.addEventListener('loadedmetadata', () => resolve(), { signal: ac.signal });
        video.addEventListener('error', () => reject(new Error('video error')),
          { signal: ac.signal });
      });
    }
    await video.play();
  })();
  ready.catch(() => { /* handled via race; avoids unhandled rejection on timeout */ });
  try {
    await Promise.race([ready, timeout]);
  } finally {
    clearTimeout(timer);
    ac.abort();
  }
}

function applyFacing(stream) {
  const track = stream.getVideoTracks()[0];
  const facing = track && track.getSettings ? track.getSettings().facingMode : undefined;
  s.front = facing !== 'environment';
  if (s.video) s.video.style.transform = s.front ? 'scaleX(-1)' : 'none';
}

// Reacts to the capture track ending while detection is running (iOS can end
// it while the app is backgrounded).
function watchTrack(stream, gen) {
  const track = stream.getVideoTracks()[0];
  if (!track) return;
  track.addEventListener('ended', () => {
    if (stale(gen) || s.stream !== stream || !s.running) return;
    // Hidden page: getUserMedia would fail; resumeCamera() retries on visible.
    if (document.visibilityState !== 'visible') return;
    recoverCamera(gen);
  });
}

// Reopens the camera once with the same constraints. On failure reports
// CameraUnavailable and stops detection.
async function recoverCamera(gen) {
  if (s.reopening || stale(gen) || !s.video) return;
  s.reopening = true;
  let ok = false;
  let stream = null;
  try {
    stream = await navigator.mediaDevices.getUserMedia(CAMERA_CONSTRAINTS);
    if (stale(gen)) { stopStream(stream); return; }
    const old = s.stream;
    s.stream = stream;
    stopStream(old);
    applyFacing(stream);
    s.video.srcObject = stream;
    await startVideo(s.video);
    if (stale(gen)) { stopStream(stream); return; }
    s.width = s.video.videoWidth;
    s.height = s.video.videoHeight;
    s.lastVideoTime = -1;
    watchTrack(stream, gen);
    ok = true;
  } catch (e) {
    console.error('hemoPose: camera reopen failed', e);
    if (stale(gen)) stopStream(stream);
  } finally {
    if (gen === s.gen) s.reopening = false;
  }
  if (stale(gen) || ok) return;
  stopTracks();
  fireError('CameraUnavailable');
  stop();
}

// Called from start() and when the page becomes visible again.
function resumeCamera() {
  if (s.disposed || !s.video || !s.stream) return;
  const track = s.stream.getVideoTracks()[0];
  if (!track || track.readyState === 'ended') {
    if (s.running) recoverCamera(s.gen);
    return;
  }
  if (s.video.paused) {
    try {
      const p = s.video.play();
      if (p && p.catch) p.catch(() => { /* ignore */ });
    } catch (_) { /* ignore */ }
  }
}

async function init(opts) {
  if (s.stream || s.landmarker || s.loading) {
    teardown(true);   // bumps gen/lmGen
  } else {
    s.gen++;          // supersede any init still awaiting getUserMedia
    s.lmGen++;
  }
  s.disposed = false;
  const gen = s.gen;
  s.opts = {
    worldPose: !!(opts && opts.worldPose),
    temporalPose: !!(opts && opts.temporalPose),
    sideways: !!(opts && opts.sideways),
  };
  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia ||
      typeof WebAssembly !== 'object') {
    throw fail('Unsupported', 'This browser cannot access the camera.');
  }
  const base = resolveBase(opts && opts.assetBase);
  s.modelBase = base + 'models/';
  const picked = pickModel(s.opts);
  s.modelFile = picked.file;
  s.mode = picked.mode;
  s.fallbackTried = false;
  s.preferredRotation = 0;
  s.lastSearch = 0;
  s.lastLandmarks = [];
  s.hasFrame = false;
  s.reopening = false;

  ensureView();
  const video = s.video;

  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia(CAMERA_CONSTRAINTS);
  } catch (e) {
    if (stale(gen)) throw aborted();
    throw mapCameraError(e);
  }
  if (stale(gen)) {
    stopStream(stream);   // never drop a stream without stopping its tracks
    throw aborted();
  }
  s.stream = stream;
  parkIfDetached();

  try {
    applyFacing(stream);
    video.srcObject = stream;
    await startVideo(video);
    if (stale(gen)) throw aborted();
    s.width = video.videoWidth;
    s.height = video.videoHeight;
  } catch (e) {
    if (stale(gen)) {
      stopStream(stream);
      throw e && e.name === 'Aborted' ? e : aborted();
    }
    stopTracks();
    removeHolder();
    throw fail('CameraUnavailable', 'Could not start the camera.', e);
  }

  try {
    await loadVision();
    const fileset = await FilesetResolver.forVisionTasks(base + 'mediapipe/wasm');
    if (stale(gen)) throw aborted();
    s.fileset = fileset;
    await loadLandmarker(gen);
  } catch (e) {
    if (stale(gen)) throw e && e.name === 'Aborted' ? e : aborted();
    stopTracks();
    removeHolder();
    throw e.name === 'ModelLoadFailed' ? e : fail('ModelLoadFailed', 'Could not load the pose model.', e);
  }

  watchTrack(stream, gen);
  if (!s.camVisibilityHandler) {
    s.camVisibilityHandler = () => {
      if (document.visibilityState === 'visible') resumeCamera();
    };
    document.addEventListener('visibilitychange', s.camVisibilityHandler);
  }
  return { width: s.width, height: s.height, front: s.front };
}

function view() {
  return ensureView();
}

function start(onPose, minIntervalMs, onError) {
  s.onPose = onPose;
  s.onError = typeof onError === 'function' ? onError : null;
  s.errorFired = false;
  s.minInterval = Math.max(0, Number(minIntervalMs) || 0);
  s.running = true;
  s.lastRun = 0;
  s.lastVideoTime = -1;
  cancelSchedule();
  schedule();
  resumeCamera();
}

function stop() {
  s.running = false;
  cancelSchedule();
}

function reset() {
  s.lastLandmarks = [];
  s.hasFrame = false;
  s.preferredRotation = 0;
  s.lastSearch = 0;
  s.lastVideoTime = -1;
  // VIDEO timestamps must be monotonic; recreate the task to restart them.
  if (s.mode === 'VIDEO' && s.landmarker && !s.disposed) {
    const old = s.landmarker;
    s.landmarker = null;
    closeLandmarker(old);
    const gen = s.gen;
    const lg = ++s.lmGen;
    const delegate = s.delegate;
    const p = (async () => {
      let lm = null;
      try {
        lm = await createLandmarker(delegate);
      } catch (e) {
        console.error('hemoPose: reset failed', e);
      }
      if (s.loading === p) s.loading = null;
      if (stale(gen, lg)) { closeLandmarker(lm); return; }
      if (lm) {
        s.landmarker = lm;
        s.lastTimestamp = 0;
      } else {
        fireError('ModelLoadFailed');
        stop();
      }
    })();
    s.loading = p;
  } else {
    s.lastTimestamp = 0;
  }
}

function dispose() { teardown(false); }

function teardown(keepView) {
  s.disposed = true;
  s.gen++;
  s.lmGen++;
  s.loading = null;
  s.reopening = false;
  stop();
  s.onPose = null;
  s.onError = null;
  stopTracks();
  if (s.landmarker) {
    closeLandmarker(s.landmarker);
    s.landmarker = null;
  }
  if (s.wakeSentinel) {
    try { s.wakeSentinel.release(); } catch (_) { /* ignore */ }
    s.wakeSentinel = null;
  }
  s.wakeWanted = false;
  if (s.visibilityHandler) {
    document.removeEventListener('visibilitychange', s.visibilityHandler);
    s.visibilityHandler = null;
  }
  if (s.camVisibilityHandler) {
    document.removeEventListener('visibilitychange', s.camVisibilityHandler);
    s.camVisibilityHandler = null;
  }
  removeHolder();
  if (!keepView) {
    if (s.root && s.root.parentNode) s.root.parentNode.removeChild(s.root);
    s.root = null;
    s.video = null;
  }
  s.frameCanvas = null;
  s.rotCanvas = null;
  s.hasFrame = false;
  s.lastLandmarks = [];
}

window.hemoPose = {
  init, view, start, stop, snapshot, reviewImage, wakeLock, reset, dispose,
};
