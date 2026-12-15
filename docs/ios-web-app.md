# iPhone web app (patient)

The patient app also runs as a web app. iPhone users can use it without a paid Apple developer account. It has the same exercises and live pose tracking as the Android app. The pose model runs on the phone in Safari using MediaPipe Pose Landmarker. The model files are self-hosted. Nothing leaves the phone except the data the app already saves.

## For patients (iPhone)

1. Open the link in Safari.
2. Tap Share, then Add to Home Screen.
3. Open the app from its Home Screen icon.
4. Allow the camera when asked.
5. If the camera was blocked, tap "aA" in the address bar, then Website Settings, then Camera, then Allow. You can also use Settings, then Safari, then Camera.
6. Sign in with email and password, or with Google. If asked, allow pop-ups for the sign-in window.

You need iOS 16.4 or later.

Android users can also open the web app in Chrome. The Android app is the preferred option.

## One-time setup (admin)

Run these steps in order.

a. Create the hosting site:

```
firebase hosting:sites:create haemophysio-patient --project haemophilia-physiotherapy-ai
```

If the site id is taken, choose another id. Then run `firebase target:apply hosting patient <site-id>` in `haemophilia_app/`. This updates `.firebaserc`.

b. In the Firebase console, go to Authentication, then Settings, then Authorized domains. Add `<site-id>.web.app` and `<site-id>.firebaseapp.com`. Do this only after the site exists.

c. If the web API key has HTTP-referrer restrictions in Google Cloud Console, add the new origins.

d. Add the CI secret `FIREBASE_SERVICE_ACCOUNT`. The Hosting Admin role is enough. CI deploys `hosting:patient` on pushes to `main` only.

e. Manual deploy:

```
cd haemophilia_app
flutter build web --release -t lib/main.dart --output build/patient_web
firebase deploy --only hosting:patient --project haemophilia-physiotherapy-ai
```

f. After the first deploy, check the headers and file types:

```
curl -I https://<site-id>.web.app/
```

- `Permissions-Policy` must include `camera=(self)`.
- A `Content-Security-Policy` header must be present.
- `/pose/mediapipe/vision_bundle.mjs` must be served as JavaScript.
- `.wasm` files must be served as `application/wasm`.

## Health screening needs an HTTPS backend

The health screening prediction and the error-frame images call the backend at `BackendConfig.baseUrl`. The default is `http://34.173.173.123:8000`, which is plain HTTP. Browsers block HTTP calls from an HTTPS page. The patient CSP `connect-src` does not list this origin.

To enable these features on web:

1. Serve the backend over HTTPS. Use a domain with TLS, or an HTTPS tunnel.
2. Build with `--dart-define=BACKEND_URL=https://...`.
3. Add that origin to `connect-src` in the patient hosting entry of `firebase.json`. Add it to `img-src` as well, for the error frames.

Until then, these two features fail on web. Exercises, sessions and history work.

## How it works (developers)

- `web/pose/hemo_pose.js` sets `window.hemoPose`. It owns the camera stream and the MediaPipe landmarker. Its payload has the same shape as the Android bridge.
- `lib/services/pose/web_pose_source*.dart` is the Dart wrapper. A conditional import selects a stub on mobile, so Android and iOS builds never compile web code.
- `live_assessment_screen.dart` uses the web source when `kIsWeb` is true. Both platforms run the same `_handlePose` logic after pose detection.

Model selection on web:

| Mode | Web model |
| --- | --- |
| Shoulder rotation and assisted elbow (temporal) | `pose_landmarker_full.task`, VIDEO |
| Elbow flexion (world coordinates) | `pose_landmarker_lite.task`, IMAGE |
| Sideways exercises (heel slide, SLR, TKE) | `pose_landmarker_lite.task`, IMAGE, with orientation search |
| All other exercises | `pose_landmarker_lite.task`, VIDEO |

Android uses ML Kit for the non-world exercises. Web uses MediaPipe for all of them. See section 7.

## Updating MediaPipe or the models

The vendored package is `@mediapipe/tasks-vision` 0.10.21. This is the closest stable npm release to Android's 0.10.26.1. npm has no 0.10.22 to 0.10.31 releases. The provenance is in `web/pose/mediapipe/VERSION.txt`.

To update:

1. Run `npm pack` in a scratch folder. Extract the tarball into a new, empty folder.
2. Copy `vision_bundle.mjs` and `wasm/*` into `web/pose/mediapipe/`.
3. Update `web/pose/mediapipe/VERSION.txt`.
4. Regenerate the checksums:

```
cd haemophilia_app/web/pose
sha256sum mediapipe/vision_bundle.mjs mediapipe/wasm/* models/*.task > CHECKSUMS.sha256
```

CI runs `sha256sum -c CHECKSUMS.sha256` before it builds. A mismatch fails the build.

The model files in `web/pose/models/` are byte copies of `android/app/src/main/assets/`. Keep them identical.

## Known limits (verify on a real iPhone)

- **Accuracy of lower-body exercises.** The lower-body thresholds were tuned on ML Kit (Android). Web uses MediaPipe. Check accuracy on a real iPhone before patients rely on it.
- **Frame rate.** Measure the frame rate on a real device.
- **Google sign-in.** Test the popup in Safari and in Home Screen mode.
- **Camera after backgrounding.** Check that the camera works after the app is sent to the background and reopened.
- **Push notifications.** Not supported on web yet. Phase 2 needs a VAPID key, `firebase-messaging-sw.js`, and a `webpush` block in Cloud Functions. In-app notifications from Firestore already work on web.
- **First load.** The first exercise downloads about 15 MB (lite model) to 19 MB (full model) of model and WASM files. The browser caches them after the first load.
- **Session tagging.** Web sessions record `pose_model` as `web_pose_landmarker_full_v1` or `web_pose_landmarker_lite_v1`. Use this value to tell web sessions apart from Android sessions.
- **Shared phones.** Firebase Auth on web keeps users signed in. Consider this on family phones.
