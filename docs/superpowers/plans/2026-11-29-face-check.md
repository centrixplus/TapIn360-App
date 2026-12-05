# Face check (feature C) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Employees register their face once in the TapIn360 app; every check-in photo is compared with it on the customer's server; a mismatch is refused twice, then saved for HR review.

**Architecture:** The customer server (`nfc_attendance`) owns every rule: a small OpenCV face engine (YuNet finder + SFace comparer, int8 ONNX models inside the module) builds a 128-number template at registration and scores each check-in photo; `/punch` refuses or flags; HR sees status, reset, exempt and review screens (`tapin_tenant` restricts who may change them). The app adds a consent + guided registration flow and a blink-before-photo step, using the ML Kit face detection it already has, and reacts to the new API codes. The master does not change.

**Tech Stack:** Odoo 20 Community (Python 3.12, `opencv-python-headless`, `numpy`), Flutter 3.44 / Dart 3.12 (Riverpod, easy_localization EN/AR, `camera`, `google_mlkit_face_detection`).

**Spec:** `docs/superpowers/specs/2026-11-29-face-check-design.md` (decisions D1–D8; § numbers below refer to it).

---

## 0. Ground rules for whoever executes this plan

- Branches (already created, both based on A+B): app worktree `~/workspace/tapin360/TapIn360-App-face` on `feature/face-check`; Odoo worktree `~/workspace/tapin360/TapIn360-Client-face` on `feature/face-check` (the main checkout `TapIn360-Client` stays on `feature/checkin-methods`: the owner's running test servers load it — never edit it). The master repo is not touched.
- **No commits during the build.** The owner tests on his phones first and commits afterwards (author Husain, no co-author line). Each task ends with a test checkpoint instead of a commit.
- **Never touch the owner's running test setup:** servers on ports 8050, 8051, 8060, 8072 and their databases (`tapin_master_dev`, `centrix-test`, `centrix-test-ar`, `tapin_template`, `tapin_b_live`). Use your own databases (`tapin_c_*`) and ports (8081–8089).
- Never call live servers (`*.tapin360.co`). Never print `android/key.properties`.
- Odoo 20 traps: inherited views cannot carry `group_ids` (use `get_view` / `fields_get` overrides as `tapin_tenant` already does); `ir.config_parameter` written from a shell is not seen by a running server; i18n export needs global options before the subcommand (`odoo-bin --addons-path=… -d DB i18n export -l pot -o FILE module`).
- Every user-visible text exists in English and Arabic (Odoo `.po` + `.pot`; app `assets/translations/{en,ar}.json`).

## 1. API contract (both sides build against exactly this)

`settings` of `POST /nfc/api/v1/login` and `GET /nfc/api/v1/status` gains:

```json
"face_check": {"required": true, "registered": false, "exempt": false}
```

`required` = company switch on and employee not exempt; `registered` = the employee has a template; `exempt` (added after code review, D9) = the employee's Exempt box, whatever the switch — the app then takes the check-in photo without the full-face rule (`photo.faces` may be 0). `photo_required` is `true` whenever `required` is.

`POST /nfc/api/v1/punch` payload gains, **on every punch sent by the new app** (photo or not):

```json
"face": {"blink": true}
```

`blink` is `true` only when the app waited for a blink before taking the photo. The server never refuses for `blink: false`; a payload **without** `face` comes from an old app.

New punch outcomes (all other responses unchanged; errors keep the shape `{"error": {"code", "message", …}}`):

| When | Status | Body |
|---|---|---|
| Face check applies, payload has no `face` | 422 | `error.code = "update_app"`, message "Update the TapIn360 app to check in." |
| Face check applies, no template | 409 | `error.code = "face_registration_required"`, message "Register your face to check in." |
| Online, face does not match (or no face found), fewer than 2 such refusals in the last 10 minutes | 422 | `error.code = "face_mismatch"`, `error.tries_left` = 1 after the first refusal, 0 after the second (0 = the next failure is saved for HR), message "Your face doesn't match. Face the camera in good light and try again." or, when no face was found, "No face found in the photo. Face the camera and try again." |
| Online third failure, or any offline mismatch | 200 | usual success body plus `"face_review": true`; `message` = the usual "Checked in at … — Site" followed by a new line and "Your face didn't match: sent to HR for review." |
| Match | 200 | usual success body (`face_review` absent or false) |
| **Offline** tap that cannot be compared (no `face` object, or no template yet) | 200 | usual success body; the tap is stored with `face_result = skipped`, `face_review = True` (D7: offline is never refused for the face) |

`face_mismatch` refusals keep the photo on the refused tap but do **not** store the `client_uuid`, so the app resends the **same** tap (same `client_uuid`) with a new photo.

New endpoint `POST /nfc/api/v1/face/register` (same Bearer token and device-binding check as `/punch`):

```json
{"photos": ["<base64 JPEG>", "<base64 JPEG>"], "consent": true, "app_version": "1.1.0", "device": {"hardware_id": "…", "local_ip": "…"}}
```

| Status | Body |
|---|---|
| 200 | `{"registered": true, "message": "Face registered."}` |
| 409 | `already_registered` "Your face is already registered. Ask HR to reset it." · `face_check_off` "Face check is not on for you." |
| 422 | `consent_required` · `invalid_photo` (same rule as punch photos) · `no_face` "No face found. Look straight at the camera and try again." · `two_faces` "More than one face in the picture. Make sure you are alone and try again." · `face_photos_differ` "The two photos do not show the same face. Try again." |
| 401 / 403 | `invalid_token` / `device_not_allowed`, as for `/punch` |

## 2. File map

### Odoo files

**TapIn360-Client / nfc_attendance** (version 1.1 → 1.2, no migration script: every new column has a default or is empty)

| File | Responsibility |
|---|---|
| Create `face/__init__.py` | `get_engine()` (the one engine of the process; tests replace it), re-exports of the template helpers |
| Create `face/engine.py` | OpenCV engine: lazy `cv2`/`numpy` import, YuNet + SFace loaded once per process, `available()`, `template()` (exactly one face), `best_face_template()` (largest face), pure-Python `pack` / `similarity` / `mean_template` |
| Create `face/onnx/face_detection_yunet_2023mar_int8.onnx`, `face/onnx/face_recognition_sface_2021dec_int8.onnx`, `face/onnx/LICENSE-yunet`, `face/onnx/LICENSE-sface` | the two int8 models and their licences (MIT, Apache 2.0) |
| Create `data/ir_config_parameter.xml` | system parameter `nfc_attendance.face_match_threshold` = 0.363 (noupdate) |
| Modify `__manifest__.py` | version 1.2, data file; **no** `external_dependencies` for OpenCV |
| Modify `models/res_company.py` | `nfc_face_check`, `nfc_face_check_since`; switching on needs the engine and switches photos on; photos cannot go off while it is on |
| Modify `models/res_config_settings.py` | related `nfc_face_check` (defined before `nfc_photo_required`), onchange ticks the photo |
| Modify `models/hr_employee.py` | face fields, `nfc_face_status`, Reset Face, exempt rights (`_nfc_face_admin`), archive clears the face, `fields_get` read-only exempt |
| Modify `models/nfc_punch.py` | reject codes `update_app`, `face_registration_required`, `face_mismatch`; `face_result`, `face_score`, `face_review`, reviewed by/at, `face_reference`; Mark Reviewed |
| Modify `models/hr_attendance.py` | `nfc_punch_ids` (for the Face review filter) |
| Modify `models/nfc_api.py` | `face_check` in settings; face check as step 8b of `/punch`; `_nfc_face_register` |
| Modify `controllers/main.py` | route `POST /nfc/api/v1/face/register` |
| Modify `models/nfc_dashboard.py`, `static/src/dashboard/attendance_dashboard.js`, `.scss` | KPI `face_review` (taps waiting) |
| Modify `views/res_config_settings_views.xml`, `views/hr_employee_views.xml`, `views/nfc_punch_views.xml`, `views/hr_attendance_views.xml` | Face Check setting, employee Face Check section + list column + "Face not registered" filter, tap form photos side by side + Mark Reviewed + "Face review" filter, Attendances "Face review" filters |
| Modify `i18n/nfc_attendance.pot`, `i18n/ar.po` | new texts, Arabic |
| Create `tests/face_common.py` | stand-in engine (`FakeFaceEngine`), `face_photo()`, `register_face()`, `FakeEngineMixin`, `FaceCase` |
| Create `tests/face_photos/face_a1.jpg`, `face_a2.jpg`, `face_b.jpg` | public-domain fixtures for the real-engine test |
| Create `tests/test_face_engine.py`, `tests/test_face_hr.py`, `tests/test_face_punch.py`, `tests/test_face_register.py` | engine; switch / employee / review; `/punch` rules + settings; registration |
| Modify `tests/__init__.py`, `tests/test_login.py`, `tests/test_status_logout.py`, `tests/test_photo.py`, `tests/test_checkin_methods.py`, `tests/test_dashboard.py`, `static/tests/attendance_dashboard.test.js` | new test modules; expected `settings` / `kpis` gain the new keys; HOOT test of the new tile |

**TapIn360-Client / tapin_tenant** (version 1.2 → 1.3, no migration script)

| File | Responsibility |
|---|---|
| Modify `models/hr_employee.py` | `_tapin_face_locked`, `_nfc_face_admin` / `_nfc_check_face_admin` overrides (client admin + support only, in a managed database); vacating a seat in place clears the face and the exemption |
| Modify `models/tapin_client_settings.py` | `nfc_face_check` in TapIn360 Settings, onchange, only the client admin / support may change it |
| Modify `models/nfc_api.py` | `_nfc_face_register` answers `403 subscription_inactive` when suspended |
| Modify `views/tapin_client_settings_views.xml`, `views/hr_employee_views.xml` | Face Check switch + note (client admin / support only), photo read-only while it is on; Reset Face button for client admin / support only |
| Modify `__manifest__.py` | version 1.3 |
| Modify `i18n/tapin_tenant.pot`, `i18n/ar.po` | new texts, Arabic |
| Create `tests/test_face_check.py`; modify `tests/__init__.py` | rights, seats, subscription |

`TapIn360-Master` does not change.

---

### App files

**TapIn360-App-face** (`~/workspace/tapin360/TapIn360-App-face`, branch `feature/face-check`)

Create:
- `lib/core/face/face_liveness.dart` — pure-Dart live-face checks: `BlinkDetector`, `HeadTurnDetector`, `RegistrationGuide` (steps, lost face, thresholds). No ML Kit or camera types.
- `lib/features/face/face_guide_camera.dart` — registration camera: front camera + live frames driving `RegistrationGuide`; takes and processes the two photos.
- `lib/features/face/face_registration_screen.dart` — the flow: consent → camera guide → `POST /face/register` → "Face registered" / refusal with **Try again**; **Not now** logs out.
- Tests: `test/core/face/face_liveness_test.dart`, `test/core/session/session_test.dart`, `test/app/router_test.dart`, `test/features/face/face_guide_camera_test.dart`, `test/features/face/face_registration_screen_test.dart`, `test/features/home/face_check_test.dart`.

Modify:
- `assets/translations/en.json`, `assets/translations/ar.json` — `face.*` texts, `result.row_face_review`, `result.reason.face_mismatch`.
- `lib/core/api/api_models.dart` — `FaceCheck` (`settings.face_check`), `LoginResult.faceCheck`, `StatusResult.faceCheck`, `PunchResult.faceReview`.
- `lib/core/api/error_codes.dart` — punch codes `update_app`, `face_registration_required`, `face_mismatch`; registration codes.
- `lib/core/api/attendance_api.dart` — `registerFace` (`POST /face/register`).
- `lib/core/session/session.dart` — `faceCheck`, `faceDeclined`, `needsFaceRegistration`, `withFaceCheck`.
- `lib/core/storage/session_store.dart` — persists `face_check`; `saveFaceCheck`.
- `lib/core/session/session_controller.dart` — face check from login / status; `registerFace`, `needFaceRegistration`, `declineFaceCheck`.
- `lib/core/photo/face_quality.dart` — `FaceInfo.leftEyeOpen` / `rightEyeOpen`.
- `lib/core/photo/mlkit_face_finder.dart` — `eyes` option (ML Kit classification) filling those fields.
- `lib/core/photo/punch_photo.dart` — `blinked`, `withBlink()`.
- `lib/core/queue/tap_record.dart`, `lib/core/queue/tap_store.dart`, `lib/core/queue/sqlite_tap_store.dart` — `triesLeft`, `faceReview`, `requeue`; database v4 (two columns; `face` added to waiting punches stored by the app before face check).
- `lib/core/queue/punch_queue.dart` — stores `face_review` / `tries_left` from the server's answers.
- `lib/core/tap/punch_body.dart` — `"face": {"blink": …}` on every punch.
- `lib/core/tap/tap_outcome.dart` — `TapSent.faceReview`; `TapRejected.clientUuid`, `triesLeft`, `canRetryFace`.
- `lib/core/tap/tap_service.dart` — outcome mapping extracted (`_outcomeOf`); `retryFace` (same tap, new photo).
- `lib/features/photo/photo_capture_screen.dart` — `waitForBlink` (one blink takes the photo; shutter fallback); `CameraCoverPreview`, `FaceOval`, `photoProblemText` made public for the registration camera.
- `lib/features/home/home_controller.dart` — `refreshStatus` returns whether it applied; `face_registration_required` flow; `retryFace`.
- `lib/features/home/home_actions.dart`, `lib/features/home/home_screen.dart` — `retryFace`; blink camera when face check is on.
- `lib/features/home/home_view.dart`, `lib/features/result/result_overlay.dart` — **Try again** for `face_mismatch`, last-try line, face-review look.
- `lib/features/login/login_screen.dart` — "Ask HR about face check." after **Not now**.
- `lib/app/router.dart` — `/face` route, pure `redirectFor`, refresh on `needsFaceRegistration`.
- Tests: `test/core/l10n_keys_test.dart`, `test/core/api/api_models_test.dart`, `test/core/api/attendance_api_test.dart`, `test/core/storage/session_store_test.dart`, `test/core/session/session_controller_test.dart`, `test/core/queue/sqlite_tap_store_test.dart`, `test/core/queue/punch_queue_test.dart` (incl. `SlowPruneStore`), `test/core/tap/tap_service_test.dart`, `test/features/photo/photo_capture_screen_test.dart`, `test/features/home/home_view_test.dart` (incl. `RecordingActions`), `test/features/login/login_screen_test.dart`, `test/helpers/face_fixtures.dart` (eye probabilities).

Unchanged on purpose: `pubspec.yaml` (no new packages; the pinned `camera_avfoundation 0.11.0+1` stays), `CameraPluginSession`, `CameraSession`, `FaceFinder`, `PhotoProcessor`, `HomeState`, `providers.dart`.

---

Website and store documents (Part W): `~/workspace/tapin360/TapIn360-Website/data/legal/app-privacy.ts` (branch `feature/app-1.1-privacy`), `~/workspace/tapin360/AppStore-Listing-TapIn360.md`, `~/workspace/tapin360/PlayStore-Listing-TapIn360.md`.

---

## Part O — Customer server (nfc_attendance, tapin_tenant)

### Commands used by every task

```bash
export SCRATCH=/private/tmp/claude-501/-Users-macbook-workspace/cb3ffbb5-c5d7-4d88-8fd6-6f1c2190ddb7/scratchpad/odoo-face
export SPIKE=/Users/macbook/.cache/tapin_face   # durable copy of the spike's dl/ (models, photos) and fixtures/
mkdir -p $SCRATCH
export ODOO=/Users/macbook/workspace/odoo/odoo20/community                 # pinned 0c02024d
export PY=/Users/macbook/workspace/venv/venv20/bin/python                 # Python 3.12.13; never pip install into it
export CLIENT=/Users/macbook/workspace/tapin360/TapIn360-Client-face        # worktree, branch feature/face-check
export ADDONS=/Users/macbook/workspace/odoo/odoo20/community/addons,/Users/macbook/workspace/tapin360/TapIn360-Client-face,/Users/macbook/workspace/tapin360/TapIn360-Master
export FACE_PKGS=$SCRATCH/face-pkgs                                        # OpenCV + numpy, outside venv20 (Task O1)

# iterate on test classes (module installed in tapin_c_client by Task O1, upgraded with -u)
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance --test-enable \
  --test-tags /nfc_attendance:TestFaceSwitch --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/run.log | tail -5
# the same with OpenCV available (real engine)
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin ...same arguments...
```

Read the result on the last line: `odoo.tests.result: 0 failed, 0 error(s) of N tests when loading database 'tapin_c_client'`; failures are the `ERROR ... FAIL:` / `ERROR:` lines (`grep -E "(FAIL|ERROR):" $SCRATCH/run.log`). Databases `tapin_c_*` only, ports 8081–8089 only (8050, 8051, 8060, 8072 and their databases belong to the owner's running setup).

Known environment failures of the full suite (unchanged by this plan): `tapin_tenant` `TestPrebuiltAssets.test_rtlcss_is_installed` (FAIL) and `test_prebuild_generates_css_in_both_directions` (ERROR) — rtlcss is not installed globally; `TestSafetyNetHttp.test_does_nothing_where_the_master_is_installed` (FAIL, needs `tapin_master` in the same database). The HOOT test `TestDashboardHoot` and `TestBannerBrowser` are skipped here (`websocket-client` not installed).

### Spike results (2026-11-29) — the engine tasks rely on these

- **Packages** (Python 3.12, wheels for macOS arm64, Linux x86_64 and aarch64): `opencv-python-headless==4.14.0.94` (PyPI 2026-07-28) and `numpy==2.5.4` (2026-10-10). Newer ones are less than two weeks old (opencv 5.1.0.95 of 2026-11-17, numpy 2.5.5 of 2026-11-15) and are not used.
- **Models**, `github.com/opencv/opencv_zoo` at commit `eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4` (2026-08-12), Git LFS files fetched from `media.githubusercontent.com`:

| File (in `nfc_attendance/face/onnx/`) | Source URL | Bytes | SHA-256 |
|---|---|---|---|
| `face_detection_yunet_2023mar_int8.onnx` | `https://media.githubusercontent.com/media/opencv/opencv_zoo/eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4/models/face_detection_yunet/face_detection_yunet_2023mar_int8.onnx` | 100,416 | `321aa5a6afabf7ecc46a3d06bfab2b579dc96eb5c3be7edd365fa04502ad9294` |
| `face_recognition_sface_2021dec_int8.onnx` | `https://media.githubusercontent.com/media/opencv/opencv_zoo/eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4/models/face_recognition_sface/face_recognition_sface_2021dec_int8.onnx` | 9,896,933 | `2b0e941e6f16cc048c20aee0c8e31f569118f65d702914540f7bfdc14048d78a` |
| `LICENSE-yunet` (MIT, Shiqi Yu) | `https://raw.githubusercontent.com/opencv/opencv_zoo/eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4/models/face_detection_yunet/LICENSE` | 1,085 | `c83b8120c50ccbd4c4f96edf53141bdd566ebb8f8e9227e415326aa1b1aba958` |
| `LICENSE-sface` (Apache 2.0) | `https://raw.githubusercontent.com/opencv/opencv_zoo/eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4/models/face_recognition_sface/LICENSE` | 11,358 | `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30` |

  (fp32 models, not used: YuNet 232,589 bytes, SFace 38,696,353 bytes; they work too, a1~a2 0.744.)
- **The int8 models work with OpenCV 4.14.0**, with one catch: the int8 YuNet caps its face scores at **0.894**, so OpenCV's usual score threshold 0.9 finds no face at all. The engine uses **0.7** (non-faces scored under 0.2). Feature length 128 float32 (512 bytes); our pure-Python cosine equals `FaceRecognizerSF.match(..., FR_COSINE)` to 4 decimals.
- **Similarities** (int8, OpenCV 4.14.0, macOS arm64), threshold 0.363: a1~a2 (same person) **0.7085**; a1~b **0.0972**, a2~b **0.1133** (different person); template = normalised mean of a1 and a2: ~a1 0.9243, ~b 0.1139; the 960 px originals scaled down by the engine: a1~a2 0.7170; largest face of a1 and b side by side ~a2 0.6862; a1 blown up to 2048×2560 and scaled back ~a1 0.9738. A plain 64×48 image and a two-face picture give `no_face` / `two_faces`; non-image bytes give `invalid_photo`.
- **Cost:** ~17 ms per photo (detect + feature) with OpenCV's 8 threads, **34 ms with `cv2.setNumThreads(1)`** (used: one request per core); `import numpy, cv2` 0.12 s and +36 MB, both models +22 MB, about 120 MB peak per worker after the first face check. Nothing is loaded until the first use.
- **Fixtures** (`nfc_attendance/tests/face_photos/`), US federal government works, **public domain** on Wikimedia Commons, resized to fit 640×640 and re-encoded (EXIF dropped):

| File | Commons file (licence line: "Public domain") | Size | Bytes | SHA-256 |
|---|---|---|---|---|
| `face_a1.jpg` | https://commons.wikimedia.org/wiki/File:Joe_Biden_presidential_portrait.jpg (Adam Schultz, White House, 2021) | 512×640 | 40,045 | `539b3646fbff57ff9855a79acd50f14d278d0d6d379d8b473ada07fc62f59410` |
| `face_a2.jpg` | https://commons.wikimedia.org/wiki/File:Joe_Biden_official_portrait_2013.jpg (David Lienemann, White House, 2013) | 500×625 | 58,439 | `af625dd760cc548a4deb192a10b1c56fea323aa547c65ce5c2ccb0ec263aacb4` |
| `face_b.jpg` | https://commons.wikimedia.org/wiki/File:President_Barack_Obama.jpg (Pete Souza, White House, 2012) | 512×640 | 52,807 | `47d7e4465ac17977d262662e956c0917386be654168097bd9034e2ff3daf8522` |

  ("Official portrait of Barack Obama.jpg" of 2009 was rejected: it is CC BY 3.0, not public domain.)
- **Prototype:** every code block of this Part was applied to a copy of `TapIn360-Client` and run (`$SPIKE/client`, databases dropped): both suites green apart from the known environment failures, with and without OpenCV; a fresh install without OpenCV refuses the switch with the "not ready" message; an upgrade from the B commit (`cc1d928`) needs no script; a live HTTP run with the real engine registered a1+a2, matched a2 (0.924) and refused b twice (0.114) before saving it for review.

### Interpretations made while planning (flag to the owner, do not silently change)

1. **Messages not fixed by the contract:** `consent_required` → "Agree to face check to register your face."; `invalid_photo` at registration → the existing punch text. The accepted-for-review message suffix follows the contract ("Your face didn't match: sent to HR for review."), not spec §3.4 ("Saved and sent to HR for review.").
2. **Face engine missing while Face check is on** (OpenCV removed after it was switched on): a check-in is **accepted** with `face_result = skipped` and `face_review = True` (an ERROR is logged; nobody is stuck at the door, HR checks the photos); a registration answers `500 server_error`.
3. **Offline and not registered / old app** (changed by the lead after review, owner's D7): an offline tap is never refused for the face — no `face` object or no template yet → accepted with `face_result = skipped`, `face_review = True` (Task O7, `test_offline_old_app_or_unregistered_is_saved_for_review`); `update_app` and `face_registration_required` refuse online taps only. Only `face_mismatch` refusals leave out the `client_uuid` (contract); after a `face_registration_required` refusal the app must send a **new** `client_uuid`, the stored one replays the 409.
4. `settings.face_check` is always sent by this server (`{"required": false, "registered": false}` when off). `registered` = `nfc_face_registered_at` is set (written and cleared together with the template). `photo_required` = company photo switch **or** `required`.
5. The refusals that count are this employee's taps with reject code `face_mismatch` received in the last 10 minutes (both "no match" and "no face found" use that code). A face check runs only for a tap that passed every other check, so other refusals never count.
6. **Who:** plain `nfc_attendance` — attendance administrators (`hr_attendance.group_hr_attendance_manager`) reset faces and exempt; the switch is in Settings (Odoo administrators). In a database the TapIn360 master has set up, `tapin_tenant` narrows all three to the client administrator and TapIn360 support (`_is_system`), so a staff user who is an attendance administrator cannot. Mark Reviewed: any attendance officer who can read the tap (a restricted officer: his employees). The template is `base.group_system` only and in no view.
7. Vacating a seat in place also clears the face and the exemption; archiving clears the face (template, photo, registration and consent), not the exemption. Switching Face check off keeps the registered faces.
8. Dashboard: the `face_review` KPI counts every tap waiting (all dates, the user's record rules), shown as a sixth tile only when it is not zero.
9. Rule tests use a stand-in engine (`FakeFaceEngine`: a face is a colour in a small PNG); one engine test class runs the real OpenCV engine and is skipped where OpenCV is not installed.

---

### Task O1: Face engine (models, licences, OpenCV engine, template maths)

**Files:**
- Create: `nfc_attendance/face/__init__.py`, `nfc_attendance/face/engine.py`
- Create: `nfc_attendance/face/onnx/face_detection_yunet_2023mar_int8.onnx`, `face_recognition_sface_2021dec_int8.onnx`, `LICENSE-yunet`, `LICENSE-sface`
- Create: `nfc_attendance/tests/face_photos/face_a1.jpg`, `face_a2.jpg`, `face_b.jpg`
- Test: create `nfc_attendance/tests/test_face_engine.py`; modify `nfc_attendance/tests/__init__.py`

- [ ] **Step 1: Baseline database and the OpenCV packages for test runs.** Fresh client database with both modules and their tests (this is also the database every later task upgrades):

```bash
dropdb --if-exists tapin_c_client
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -i nfc_attendance,tapin_tenant --test-enable \
  --test-tags /nfc_attendance,/tapin_tenant --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/baseline.log | tail -1
```

Expected: `2 failed, 1 error(s) of 292 tests` — only the three known environment failures (`grep -E "(FAIL|ERROR):" $SCRATCH/baseline.log`). Then put OpenCV and numpy in a separate folder (venv20 stays untouched):

```bash
$PY -m pip install --target $FACE_PKGS opencv-python-headless==4.14.0.94 numpy==2.5.4
PYTHONPATH=$FACE_PKGS $PY -c "import cv2, numpy; print(cv2.__version__, numpy.__version__)"
$PY -c "import cv2" 2>&1 | tail -1
```

Expected: `4.14.0 2.5.4`, then `ModuleNotFoundError: No module named 'cv2'` (venv20 alone has no OpenCV).

- [ ] **Step 2: Model files and licences.** Copy them from the spike (already checked) or, if `$SPIKE` is gone, download them from the pinned commit; then check the sums:

```bash
mkdir -p $CLIENT/nfc_attendance/face/onnx
cd $CLIENT/nfc_attendance/face/onnx
if [ -d $SPIKE/dl/models ]; then
  cp $SPIKE/dl/models/face_detection_yunet_2023mar_int8.onnx $SPIKE/dl/models/face_recognition_sface_2021dec_int8.onnx .
  cp $SPIKE/dl/models/LICENSE.yunet LICENSE-yunet; cp $SPIKE/dl/models/LICENSE.sface LICENSE-sface
else
  ZOO=opencv/opencv_zoo/eb9f4f2d4b79b58e5513b5d25d5f0243a8357bf4/models
  curl -sSfL -o face_detection_yunet_2023mar_int8.onnx https://media.githubusercontent.com/media/$ZOO/face_detection_yunet/face_detection_yunet_2023mar_int8.onnx
  curl -sSfL -o face_recognition_sface_2021dec_int8.onnx https://media.githubusercontent.com/media/$ZOO/face_recognition_sface/face_recognition_sface_2021dec_int8.onnx
  curl -sSfL -o LICENSE-yunet https://raw.githubusercontent.com/$ZOO/face_detection_yunet/LICENSE
  curl -sSfL -o LICENSE-sface https://raw.githubusercontent.com/$ZOO/face_recognition_sface/LICENSE
fi
shasum -a 256 *
```

Expected exactly:

```text
cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30  LICENSE-sface
c83b8120c50ccbd4c4f96edf53141bdd566ebb8f8e9227e415326aa1b1aba958  LICENSE-yunet
321aa5a6afabf7ecc46a3d06bfab2b579dc96eb5c3be7edd365fa04502ad9294  face_detection_yunet_2023mar_int8.onnx
2b0e941e6f16cc048c20aee0c8e31f569118f65d702914540f7bfdc14048d78a  face_recognition_sface_2021dec_int8.onnx
```

(A 131-byte `.onnx` is a Git LFS pointer: the wrong URL was used.)

- [ ] **Step 3: Test photos.** Copy the three fixtures from the spike and check them:

```bash
mkdir -p $CLIENT/nfc_attendance/tests/face_photos
cp $SPIKE/fixtures/face_a1.jpg $SPIKE/fixtures/face_a2.jpg $SPIKE/fixtures/face_b.jpg $CLIENT/nfc_attendance/tests/face_photos/
shasum -a 256 $CLIENT/nfc_attendance/tests/face_photos/*
```

Expected: the three SHA-256 sums of the fixtures table above. If `$SPIKE` is gone, rebuild them (the sums may then differ slightly; the test margins allow it): download the 960 px renditions with a plain client name, e.g. `curl -sSfL -A "face-fixture/0.1" -o $SCRATCH/a1.jpg "https://upload.wikimedia.org/wikipedia/commons/thumb/6/68/Joe_Biden_presidential_portrait.jpg/960px-Joe_Biden_presidential_portrait.jpg"`, `.../thumb/f/f4/Joe_Biden_official_portrait_2013.jpg/500px-Joe_Biden_official_portrait_2013.jpg` (a2) and `.../thumb/8/8d/President_Barack_Obama.jpg/960px-President_Barack_Obama.jpg` (b), then shrink each with this script (`$SCRATCH/shrink.py`, run as `$PY -I $SCRATCH/shrink.py $SCRATCH/a1.jpg $CLIENT/nfc_attendance/tests/face_photos/face_a1.jpg ...`):

```python
"""Fit portraits into 640x640 and save each as a JPEG of at most 60 KB (no EXIF)."""
import io
import sys
from pathlib import Path

from PIL import Image

for source, target in zip(sys.argv[1::2], sys.argv[2::2]):
    with Image.open(source) as image:
        image = image.convert('RGB')
        image.thumbnail((640, 640), Image.LANCZOS)
        for quality in range(85, 40, -5):
            buffer = io.BytesIO()
            image.save(buffer, 'JPEG', quality=quality, optimize=True)
            if buffer.tell() <= 60 * 1024:
                Path(target).write_bytes(buffer.getvalue())
                print(target, image.size, quality, buffer.tell())
                break
```

- [ ] **Step 4: Write the failing test** — create `nfc_attendance/tests/test_face_engine.py`:

```python
"""The face engine (face check spec §3.5).

Template maths runs everywhere. The OpenCV test runs only where opencv-python-headless and numpy
are installed (skipped otherwise), on public-domain photos (tests/face_photos, US government works,
Wikimedia Commons, resized to fit 640 px):
- face_a1.jpg: "Joe Biden presidential portrait.jpg" (Adam Schultz, 2021, public domain),
  https://commons.wikimedia.org/wiki/File:Joe_Biden_presidential_portrait.jpg
- face_a2.jpg: "Joe Biden official portrait 2013.jpg" (David Lienemann, 2013, public domain),
  https://commons.wikimedia.org/wiki/File:Joe_Biden_official_portrait_2013.jpg
- face_b.jpg: "President Barack Obama.jpg" (Pete Souza, 2012, public domain),
  https://commons.wikimedia.org/wiki/File:President_Barack_Obama.jpg
Measured with OpenCV 4.14.0 (int8 models): a1~a2 0.709, a1~b 0.097, a2~b 0.113."""
import io
import unittest

from PIL import Image

from odoo.tests import BaseCase, tagged
from odoo.tools import file_open

from odoo.addons.nfc_attendance.face import TEMPLATE_BYTES, FaceError, get_engine, mean_template, pack, similarity
from odoo.addons.nfc_attendance.face.engine import OpenCvFaceEngine

THRESHOLD = 0.363


def photo(name):
    with file_open(f'nfc_attendance/tests/face_photos/{name}', 'rb') as file:
        return file.read()


def jpeg(image):
    buffer = io.BytesIO()
    image.save(buffer, 'JPEG', quality=90)
    return buffer.getvalue()


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestTemplates(BaseCase):

    def test_pack_similarity_mean(self):
        first = pack([3.0, 4.0] + [0.0] * 126)
        second = pack([0.0, 1.0] + [0.0] * 126)
        self.assertEqual(len(first), TEMPLATE_BYTES)
        self.assertEqual(TEMPLATE_BYTES, 512)
        self.assertAlmostEqual(similarity(first, first), 1.0, places=6)
        self.assertAlmostEqual(similarity(first, second), 0.8, places=6)
        mean = mean_template(first, second)
        self.assertAlmostEqual(similarity(mean, first), similarity(mean, second), places=6)
        with self.assertRaises(ValueError):
            pack([0.0] * 128)
        with self.assertRaises(ValueError):
            pack([1.0] * 127)

    def test_missing_models_mean_not_available(self):
        self.assertFalse(OpenCvFaceEngine(models_dir='/nonexistent').available())


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestOpenCvEngine(BaseCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.engine = get_engine()
        if not cls.engine.available():
            raise unittest.SkipTest("opencv-python-headless and numpy are not installed")

    def test_same_person_matches_other_person_does_not(self):
        a1, a2, b = (self.engine.template(photo(name)) for name in ('face_a1.jpg', 'face_a2.jpg', 'face_b.jpg'))
        self.assertEqual(len(a1), TEMPLATE_BYTES)
        self.assertGreater(similarity(a1, a2), THRESHOLD + 0.2)
        self.assertLess(similarity(a1, b), THRESHOLD - 0.15)
        self.assertLess(similarity(a2, b), THRESHOLD - 0.15)
        mean = mean_template(a1, a2)
        self.assertGreater(similarity(mean, a1), 0.8)
        self.assertLess(similarity(mean, b), THRESHOLD)

    def test_faces_found(self):
        first = Image.open(io.BytesIO(photo('face_a1.jpg')))
        second = Image.open(io.BytesIO(photo('face_b.jpg')))
        pair = Image.new('RGB', (first.width + second.width, max(first.height, second.height)), 'white')
        pair.paste(first, (0, 0))
        pair.paste(second, (first.width, 0))
        with self.assertRaises(FaceError) as two:
            self.engine.template(jpeg(pair))
        self.assertEqual(two.exception.code, 'two_faces')
        # at check-in the largest face counts (here the first photo's)
        best = self.engine.best_face_template(jpeg(pair))
        self.assertGreater(similarity(best, self.engine.template(photo('face_a2.jpg'))), THRESHOLD)
        blank = jpeg(Image.new('RGB', (64, 48), (180, 120, 60)))
        with self.assertRaises(FaceError) as none:
            self.engine.template(blank)
        self.assertEqual(none.exception.code, 'no_face')
        self.assertIsNone(self.engine.best_face_template(blank))
        with self.assertRaises(FaceError) as invalid:
            self.engine.template(b'not an image')
        self.assertEqual(invalid.exception.code, 'invalid_photo')
        self.assertIsNone(self.engine.best_face_template(b'not an image'))

    def test_large_photos_are_scaled_down(self):
        large = Image.open(io.BytesIO(photo('face_a1.jpg'))).resize((2048, 2560))
        self.assertGreater(similarity(self.engine.template(jpeg(large)), self.engine.template(photo('face_a1.jpg'))),
                           0.9)
```

and register it at the end of `nfc_attendance/tests/__init__.py`:

Replace:

```python
from . import test_checkin_methods
```

with:

```python
from . import test_checkin_methods
from . import test_face_engine
```

- [ ] **Step 5: Run it, expect a failure:**

```bash
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance --test-enable \
  --test-tags /nfc_attendance:TestTemplates,/nfc_attendance:TestOpenCvEngine --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/run.log | grep -E "No module|(FAIL|ERROR):|tests when"
```

Expected: `ModuleNotFoundError: No module named 'odoo.addons.nfc_attendance.face'` (the test module cannot be imported).

- [ ] **Step 6: Implement the engine** — create `nfc_attendance/face/engine.py`:

```python
"""Face engine of Face check (face check spec §3.5): OpenCV's YuNet finds faces, SFace turns a face
into 128 numbers (the template). Both int8 ONNX models ship in ./onnx with their licences (YuNet:
MIT, SFace: Apache 2.0), from github.com/opencv/opencv_zoo at commit eb9f4f2d.

OpenCV and numpy are optional: they are imported on first use, so the module installs and runs
without them; ``available()`` is then False and only switching Face check on is refused.
Server packages (Python 3.12): ``opencv-python-headless==4.14.0.94``, ``numpy==2.5.4``.

The models are loaded once per worker process. Templates are 128 float32 of unit length (512
bytes); similarity is their cosine (OpenCV's SFace match threshold: 0.363)."""
import logging
import math
import os
import struct
import threading

_logger = logging.getLogger(__name__)

MODELS_DIR = os.path.join(os.path.dirname(__file__), 'onnx')
DETECTOR_MODEL = 'face_detection_yunet_2023mar_int8.onnx'
RECOGNIZER_MODEL = 'face_recognition_sface_2021dec_int8.onnx'
# The int8 YuNet caps its face scores at about 0.89 (OpenCV 4.14), so OpenCV's usual 0.9 finds
# nothing; non-faces score under 0.2 (spike 2026-11-29).
SCORE_THRESHOLD = 0.7
NMS_THRESHOLD = 0.3
MAX_SIDE = 640            # larger photos are scaled down first (the app sends 640 px)
TEMPLATE_SIZE = 128
TEMPLATE_FORMAT = f'<{TEMPLATE_SIZE}f'
TEMPLATE_BYTES = struct.calcsize(TEMPLATE_FORMAT)   # 512


class FaceError(Exception):
    """A photo the engine cannot use; ``code``: 'invalid_photo', 'no_face' or 'two_faces'."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def pack(values):
    """128 numbers -> template bytes (scaled to unit length)."""
    values = [float(value) for value in values]
    norm = math.sqrt(sum(value * value for value in values))
    if len(values) != TEMPLATE_SIZE or not norm:
        raise ValueError("a face template is 128 numbers, not all zero")
    return struct.pack(TEMPLATE_FORMAT, *(value / norm for value in values))


def unpack(template):
    return struct.unpack(TEMPLATE_FORMAT, bytes(template))


def similarity(first, second):
    """Cosine similarity of two templates, -1 to 1 (same person from about 0.363)."""
    return sum(a * b for a, b in zip(unpack(first), unpack(second), strict=True))


def mean_template(first, second):
    """The template of two photos of one face: their normalised mean."""
    return pack(a + b for a, b in zip(unpack(first), unpack(second), strict=True))


class OpenCvFaceEngine:
    """YuNet + SFace. One instance per process (``ENGINE``); thread-safe."""

    def __init__(self, models_dir=MODELS_DIR):
        self._models_dir = models_dir
        self._load_lock = threading.Lock()
        self._run_lock = threading.Lock()   # detector input size and models are shared state
        self._loaded = None                 # (cv2, numpy, detector, recognizer)
        self._failed = False

    def available(self):
        """OpenCV, numpy and both model files load (tried once per process)."""
        return self._load() is not None

    def _load(self):
        if self._loaded is None and not self._failed:
            with self._load_lock:
                if self._loaded is None and not self._failed:
                    try:
                        import cv2  # noqa: PLC0415 — optional dependency, see the module docstring
                        import numpy  # noqa: PLC0415
                        cv2.setNumThreads(1)   # one request = one core; Odoo runs one worker per core
                        detector = cv2.FaceDetectorYN.create(
                            os.path.join(self._models_dir, DETECTOR_MODEL), "", (320, 320),
                            SCORE_THRESHOLD, NMS_THRESHOLD, 5000)
                        recognizer = cv2.FaceRecognizerSF.create(
                            os.path.join(self._models_dir, RECOGNIZER_MODEL), "")
                        self._loaded = (cv2, numpy, detector, recognizer)
                    except Exception as error:  # noqa: BLE001 — ImportError, cv2.error: not available
                        self._failed = True
                        _logger.warning("Face check: the face engine is not available (%s)", error)
        return self._loaded

    def _faces(self, image):
        """(picture, faces largest first). Raises FaceError('invalid_photo') for unreadable bytes."""
        loaded = self._load()
        if loaded is None:
            raise RuntimeError("the face engine is not available")
        cv2, numpy, detector, _recognizer = loaded
        picture = cv2.imdecode(numpy.frombuffer(bytes(image), numpy.uint8), cv2.IMREAD_COLOR)
        if picture is None:
            raise FaceError('invalid_photo')
        height, width = picture.shape[:2]
        scale = MAX_SIDE / max(height, width)
        if scale < 1:
            width, height = max(1, round(width * scale)), max(1, round(height * scale))
            picture = cv2.resize(picture, (width, height), interpolation=cv2.INTER_AREA)
        with self._run_lock:
            detector.setInputSize((width, height))
            _count, found = detector.detect(picture)
        faces = [] if found is None else sorted(found, key=lambda face: face[2] * face[3], reverse=True)
        return picture, faces

    def _template(self, picture, face):
        recognizer = self._loaded[3]
        with self._run_lock:
            feature = recognizer.feature(recognizer.alignCrop(picture, face))
        return pack(feature.reshape(-1).tolist())

    def template(self, image):
        """Registration: the template of the only face in the photo.
        Raises FaceError 'invalid_photo', 'no_face' or 'two_faces'."""
        picture, faces = self._faces(image)
        if not faces:
            raise FaceError('no_face')
        if len(faces) > 1:
            raise FaceError('two_faces')
        return self._template(picture, faces[0])

    def best_face_template(self, image):
        """Check-in: the template of the largest face, or None when no face is found."""
        try:
            picture, faces = self._faces(image)
        except FaceError:
            return None
        return self._template(picture, faces[0]) if faces else None


ENGINE = OpenCvFaceEngine()
```

and `nfc_attendance/face/__init__.py`:

```python
"""Face check engine (see engine.py). Callers use ``face.get_engine()``; tests replace it with a
stand-in (tests/face_common.py)."""
from . import engine
from .engine import TEMPLATE_BYTES, FaceError, mean_template, pack, similarity  # noqa: F401


def get_engine():
    """The process-wide OpenCV face engine (models loaded on first use)."""
    return engine.ENGINE
```

The package is imported by the models (Tasks O2, O6–O8); it never imports OpenCV at import time, so the module installs without it. Do **not** add OpenCV to `external_dependencies` in the manifest.

- [ ] **Step 7: Run without OpenCV, then with it:**

```bash
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance --test-enable \
  --test-tags /nfc_attendance:TestTemplates,/nfc_attendance:TestOpenCvEngine --stop-after-init --http-port=8081 2>&1 | grep -E "skipped|(FAIL|ERROR):|tests when"
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance --test-enable \
  --test-tags /nfc_attendance:TestTemplates,/nfc_attendance:TestOpenCvEngine --stop-after-init --http-port=8081 2>&1 | grep -E "skipped|(FAIL|ERROR):|tests when"
```

Expected, first run: `skipped setUpClass (...TestOpenCvEngine) : opencv-python-headless and numpy are not installed` and `0 failed, 0 error(s) of 2 tests`; second run: no skip line, `0 failed, 0 error(s) of 5 tests`.

- [ ] **Checkpoint:** `git -C $CLIENT status --short` lists `nfc_attendance/face/`, `nfc_attendance/tests/face_photos/`, `nfc_attendance/tests/test_face_engine.py` and the modified `tests/__init__.py`. No commit.

### Task O2: Company switch — Face check, photo coupling, engine check, threshold parameter

**Files:**
- Modify: `nfc_attendance/models/res_company.py`, `nfc_attendance/models/res_config_settings.py`, `nfc_attendance/views/res_config_settings_views.xml`, `nfc_attendance/__manifest__.py`
- Create: `nfc_attendance/data/ir_config_parameter.xml`
- Test: create `nfc_attendance/tests/face_common.py`, `nfc_attendance/tests/test_face_hr.py`; modify `nfc_attendance/tests/__init__.py`

- [ ] **Step 1: Test helpers** — create `nfc_attendance/tests/face_common.py` (used by every later face test; `register_face` writes the employee fields of Task O3, `FaceCase.face_punch` the payload of Task O7):

```python
"""Face check test helpers: a stand-in for the OpenCV engine, and photos it understands.

A face is a colour: ``face_photo('owner')`` is a PNG the stand-in reads as the owner's face,
``face_photo('owner', 'colleague')`` holds two faces, ``face_photo()`` none. Templates of the same
person are equal (similarity 1.0), of two people orthogonal (0.0); 'lookalike' scores 0.4 with the
owner (a match at the default threshold 0.363, no match at 0.5)."""
import io
from unittest.mock import patch

from PIL import Image

from odoo import fields
from odoo.tools import BinaryBytes

from odoo.addons.nfc_attendance.face import FaceError, pack

from .common import NfcApiCase

COLOURS = {'owner': (200, 30, 30), 'colleague': (30, 30, 200), 'lookalike': (30, 160, 30)}
NO_FACE = (128, 128, 128)
_VECTORS = {
    'owner': [1.0] + [0.0] * 127,
    'colleague': [0.0, 1.0] + [0.0] * 126,
    'lookalike': [0.4, 0.0, 0.916515139] + [0.0] * 125,
}
TEMPLATES = {person: pack(vector) for person, vector in _VECTORS.items()}
PEOPLE = {colour: person for person, colour in COLOURS.items()}


def face_photo(*people, size=(48, 24)):
    """PNG bytes: one colour band per face, left to right; grey = no face."""
    image = Image.new('RGB', size, NO_FACE)
    if people:
        width = size[0] // len(people)
        for index, person in enumerate(people):
            image.paste(COLOURS[person], (index * width, 0, (index + 1) * width, size[1]))
    buffer = io.BytesIO()
    image.save(buffer, 'PNG')
    return buffer.getvalue()


class FakeFaceEngine:
    """Same interface as face.engine.OpenCvFaceEngine (available, template, best_face_template)."""

    def __init__(self):
        self.ready = True

    def available(self):
        return self.ready

    @staticmethod
    def _people(image):
        try:
            with Image.open(io.BytesIO(bytes(image))) as picture:
                picture = picture.convert('RGB')
                row = [picture.getpixel((x, picture.height // 2)) for x in range(picture.width)]
        except Exception:  # noqa: BLE001
            raise FaceError('invalid_photo') from None
        return [PEOPLE[colour] for colour in dict.fromkeys(row) if colour in PEOPLE]

    def template(self, image):
        people = self._people(image)
        if not people:
            raise FaceError('no_face')
        if len(people) > 1:
            raise FaceError('two_faces')
        return TEMPLATES[people[0]]

    def best_face_template(self, image):
        try:
            people = self._people(image)
        except FaceError:
            return None
        return TEMPLATES[people[0]] if people else None


def register_face(employee, person='owner'):
    """The employee's face as the app's registration leaves it."""
    employee.sudo().write({
        'nfc_face_template': BinaryBytes(TEMPLATES[person]),
        'nfc_face_photo': BinaryBytes(face_photo(person)),
        'nfc_face_registered_at': fields.Datetime.now(),
    })


class FakeEngineMixin:
    """Replaces the OpenCV engine with FakeFaceEngine for the whole test class."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.engine = FakeFaceEngine()
        cls.startClassPatcher(patch('odoo.addons.nfc_attendance.face.get_engine', return_value=cls.engine))

    def setUp(self):
        super().setUp()
        self.engine.ready = True


class FaceCase(FakeEngineMixin, NfcApiCase):
    """The app's API with Face check on for the company (stand-in engine)."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.company.nfc_face_check = True

    def face_punch(self, token, person='owner', blink=True, lang='en', **overrides):
        """A punch of the new app: the photo shows ``person`` (None: no face)."""
        photo = face_photo(person) if person else face_photo()
        return self.punch(token, lang=lang, photo=photo, face={'blink': blink}, **overrides)
```

- [ ] **Step 2: Write the failing test** — create `nfc_attendance/tests/test_face_hr.py` with:

```python
"""Face check for HR: the switch, the employee's face, the review of taps (face check spec §3.1–3.3)."""
from datetime import timedelta

from odoo import fields
from odoo.exceptions import AccessError, UserError
from odoo.tests import TransactionCase, new_test_user, tagged

from .face_common import FakeEngineMixin, register_face


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFaceSwitch(FakeEngineMixin, TransactionCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.company = cls.env.company

    def test_switching_on_switches_photos_on_and_stamps_the_time(self):
        self.company.write({'nfc_photo_required': False, 'nfc_face_check': False})
        self.company.nfc_face_check = True
        self.assertTrue(self.company.nfc_photo_required)
        first = self.company.nfc_face_check_since
        self.assertGreaterEqual(first, fields.Datetime.now() - timedelta(minutes=1))
        self.company.nfc_face_check_since = first - timedelta(days=1)
        self.company.nfc_face_check = True                      # already on: unchanged
        self.assertEqual(self.company.nfc_face_check_since, first - timedelta(days=1))
        self.company.nfc_face_check = False                     # off keeps the last switch-on time
        self.company.nfc_face_check = True
        self.assertGreater(self.company.nfc_face_check_since, first - timedelta(days=1))

    def test_photos_cannot_go_off_while_face_check_is_on(self):
        self.company.nfc_face_check = True
        with self.assertRaisesRegex(UserError, "Switch Face check off first"):
            self.company.nfc_photo_required = False
        with self.assertRaisesRegex(UserError, "Switch Face check off first"):
            self.company.write({'nfc_face_check': True, 'nfc_photo_required': False})
        self.company.write({'nfc_face_check': False, 'nfc_photo_required': False})
        self.assertFalse(self.company.nfc_photo_required)

    def test_engine_missing_refuses_switching_on(self):
        self.engine.ready = False
        with self.assertRaisesRegex(UserError, "Face check is not ready on this server. Contact TapIn360 support."):
            self.company.nfc_face_check = True
        self.company.nfc_face_check = False                     # switching off always works

    def test_settings(self):
        self.company.write({'nfc_photo_required': False, 'nfc_face_check': False})
        settings = self.env['res.config.settings'].create({'nfc_face_check': True})
        self.assertTrue(settings.nfc_photo_required, "the onchange ticks the photo too")
        settings.execute()
        self.assertTrue(self.company.nfc_face_check and self.company.nfc_photo_required)
        # both off in one save: Face check is written first
        self.env['res.config.settings'].create({'nfc_face_check': False, 'nfc_photo_required': False}).execute()
        self.assertFalse(self.company.nfc_face_check or self.company.nfc_photo_required)
        self.company.nfc_face_check = True
        with self.assertRaisesRegex(UserError, "Switch Face check off first"):
            self.env['res.config.settings'].create({'nfc_photo_required': False}).execute()

    def test_threshold_parameter_ships_with_the_module(self):
        self.assertEqual(self.env['ir.config_parameter'].sudo().get_float('nfc_attendance.face_match_threshold'),
                         0.363)
```

and register it:

Replace:

```python
from . import test_face_engine
```

with:

```python
from . import test_face_engine
from . import test_face_hr
```

- [ ] **Step 3: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceSwitch` → FAIL/ERROR in all five tests (`ValueError: Invalid field 'nfc_face_check' on model 'res.company'`; `get_float` returns 0.0).

- [ ] **Step 4: Implement the company fields** — in `nfc_attendance/models/res_company.py`:

Replace:

```python
from odoo import api, fields, models
```

with:

```python
from odoo import api, fields, models
from odoo.exceptions import UserError

from .. import face
```

Replace:

```python
            "time may arrive without a photo and is still accepted.")
```

with:

```python
            "time may arrive without a photo and is still accepted.")

    nfc_face_check = fields.Boolean(
        string="Face Check",
        help="Employees register their face once in the app; each check-in photo must match. "
             "Exempt employees on their Employees form.")
    nfc_face_check_since = fields.Datetime(
        string="Face Check Since", readonly=True,
        help="When Face check was last switched on. A tap queued offline on a phone before this time "
             "is accepted without a face check.")
```

Replace:

```python
    def write(self, vals):
        # Also reached from Settings: res.config.settings.nfc_photo_required is related to this field.
        switched_on = self.browse()
```

with:

```python
    def write(self, vals):
        # Face check needs the photo on every tap and the face engine on this server (face check spec §3.1).
        face_on = self.browse()
        if vals.get('nfc_face_check'):
            face_on = self.filtered(lambda company: not company.nfc_face_check)
            if face_on and not face.get_engine().available():
                raise UserError(self.env._("Face check is not ready on this server. Contact TapIn360 support."))
            if face_on and 'nfc_photo_required' not in vals:
                vals = dict(vals, nfc_photo_required=True)
        if 'nfc_photo_required' in vals and not vals['nfc_photo_required'] and any(
                vals.get('nfc_face_check', company.nfc_face_check) for company in self):
            raise UserError(self.env._("Face check needs the photo on every tap. Switch Face check off first."))
        # Also reached from Settings: res.config.settings.nfc_photo_required is related to this field.
        switched_on = self.browse()
```

Replace:

```python
        if switched_on:
            super(ResCompany, switched_on).write({'nfc_photo_required_since': fields.Datetime.now()})
        return result
```

with:

```python
        if switched_on:
            super(ResCompany, switched_on).write({'nfc_photo_required_since': fields.Datetime.now()})
        if face_on:
            super(ResCompany, face_on).write({'nfc_face_check_since': fields.Datetime.now()})
        return result
```

- [ ] **Step 5: Settings** — in `nfc_attendance/models/res_config_settings.py` (the field must come **before** `nfc_photo_required`: Odoo writes related fields in definition order, and photos may only go off once Face check is off):

Replace:

```python
from odoo import fields, models
```

with:

```python
from odoo import api, fields, models
```

Replace:

```python
    nfc_photo_required = fields.Boolean(related='company_id.nfc_photo_required', readonly=False)
```

with:

```python
    # Before nfc_photo_required: Odoo writes related fields in definition order, and photos can only
    # go off once Face check is off.
    nfc_face_check = fields.Boolean(related='company_id.nfc_face_check', readonly=False)
    nfc_photo_required = fields.Boolean(related='company_id.nfc_photo_required', readonly=False)

    @api.onchange('nfc_face_check')
    def _onchange_nfc_face_check(self):
        if self.nfc_face_check:
            self.nfc_photo_required = True
```

In `nfc_attendance/views/res_config_settings_views.xml`:

Replace:

```xml
                        <field name="nfc_photo_required"/>
                    </setting>
```

with:

```xml
                        <field name="nfc_photo_required" readonly="nfc_face_check"/>
                    </setting>
                    <setting string="Face Check" company_dependent="1"
                             help="Employees register their face once in the app; each check-in photo must match. Exempt employees on their Employees form.">
                        <field name="nfc_face_check"/>
                    </setting>
```

- [ ] **Step 6: Threshold parameter and manifest** — create `nfc_attendance/data/ir_config_parameter.xml`:

```xml
<?xml version="1.0" encoding="utf-8"?>
<odoo noupdate="1">
    <!-- Face check: the cosine similarity from which a check-in photo matches the registered face
         (OpenCV's threshold for SFace). Changed only by TapIn360 support. -->
    <record id="face_match_threshold" model="ir.config_parameter">
        <field name="key">nfc_attendance.face_match_threshold</field>
        <field name="value">0.363</field>
    </record>
</odoo>
```

In `nfc_attendance/__manifest__.py`:

Replace:

```python
    'version': '1.1',
```

with:

```python
    'version': '1.2',
```

Replace:

```python
    'data': [
        'views/nfc_card_views.xml',
```

with:

```python
    'data': [
        'data/ir_config_parameter.xml',
        'views/nfc_card_views.xml',
```

(`external_dependencies` stays `{'python': ['xlsxwriter']}`.)

- [ ] **Step 7: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceSwitch,/nfc_attendance:TestPhoto` → `0 failed, 0 error(s)` (TestPhoto: the photo switch is unchanged while Face check is off).

- [ ] **Checkpoint:** `git -C $CLIENT diff --stat` shows `res_company.py`, `res_config_settings.py`, `res_config_settings_views.xml`, `__manifest__.py` and `tests/__init__.py`; `data/ir_config_parameter.xml`, `tests/face_common.py` and `tests/test_face_hr.py` are new. No commit.

### Task O3: Employee face — fields, status, Reset Face, exempt, archive, views

**Files:**
- Modify: `nfc_attendance/models/hr_employee.py` (whole file below), `nfc_attendance/views/hr_employee_views.xml`
- Test: append to `nfc_attendance/tests/test_face_hr.py`

- [ ] **Step 1: Write the failing test** — append to `nfc_attendance/tests/test_face_hr.py`:

```python
@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFaceEmployee(FakeEngineMixin, TransactionCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.env.company.nfc_face_check = True
        cls.admin = new_test_user(
            cls.env, 'face_adm', groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_manager')
        cls.officer = new_test_user(
            cls.env, 'face_off', groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_user')
        cls.employee = cls.env['hr.employee'].create({'name': 'Face Employee'})

    def test_status(self):
        self.assertEqual(self.employee.nfc_face_status, 'not_registered')
        register_face(self.employee)
        self.assertEqual(self.employee.nfc_face_status, 'registered')
        self.employee.nfc_face_exempt = True
        self.assertEqual(self.employee.nfc_face_status, 'exempt')
        self.env.company.nfc_face_check = False
        self.assertEqual(self.employee.nfc_face_status, 'off')

    def test_reset_face(self):
        register_face(self.employee)
        with self.assertRaisesRegex(AccessError, "reset a face"):
            self.employee.with_user(self.officer).action_nfc_face_reset()
        self.employee.with_user(self.admin).action_nfc_face_reset()
        employee = self.employee.sudo()
        self.assertFalse(employee.nfc_face_template or employee.nfc_face_photo or employee.nfc_face_registered_at)
        self.assertEqual(self.employee.nfc_face_status, 'not_registered')

    def test_exempt_only_for_administrators(self):
        with self.assertRaisesRegex(AccessError, "exempt an employee"):
            self.employee.with_user(self.officer).nfc_face_exempt = True
        self.employee.with_user(self.admin).nfc_face_exempt = True
        self.assertTrue(self.employee.nfc_face_exempt)
        fields_info = self.env['hr.employee'].with_user(self.officer).fields_get(['nfc_face_exempt'], ['readonly'])
        self.assertTrue(fields_info['nfc_face_exempt']['readonly'])
        fields_info = self.env['hr.employee'].with_user(self.admin).fields_get(['nfc_face_exempt'], ['readonly'])
        self.assertFalse(fields_info['nfc_face_exempt']['readonly'])

    def test_face_fields_are_written_by_the_app_only(self):
        register_face(self.employee)
        for user in (self.officer, self.admin):
            with self.subTest(user=user.login), self.assertRaisesRegex(AccessError, "Reset Face"):
                self.employee.with_user(user).write({'nfc_face_registered_at': False})

    def test_template_is_system_only(self):
        register_face(self.employee)
        for user in (self.officer, self.admin):
            with self.subTest(user=user.login):
                employee = self.employee.with_user(user)
                with self.assertRaises(AccessError):
                    employee.read(['nfc_face_template'])
                self.assertNotIn('nfc_face_template', employee.fields_get())
                self.assertTrue(employee.read(['nfc_face_photo'])[0]['nfc_face_photo'], "HR sees the photo")
        arch = self.env['hr.employee'].get_views([(False, 'form'), (False, 'list')])['views']
        self.assertNotIn('nfc_face_template', arch['form']['arch'] + arch['list']['arch'])

    def test_archive_deletes_the_face(self):
        register_face(self.employee)
        self.employee.action_archive()
        employee = self.employee.sudo()
        self.assertFalse(employee.nfc_face_template or employee.nfc_face_photo or employee.nfc_face_registered_at)
        self.employee.action_unarchive()
        self.assertFalse(self.employee.sudo().nfc_face_template, "restoring does not bring it back")

    def test_face_not_registered_filter(self):
        registered = self.env['hr.employee'].create({'name': 'Registered'})
        register_face(registered)
        exempt = self.env['hr.employee'].create({'name': 'Exempt', 'nfc_face_exempt': True})
        domain = [('company_id.nfc_face_check', '=', True), ('nfc_face_exempt', '=', False),
                  ('nfc_face_registered_at', '=', False)]
        found = self.env['hr.employee'].with_user(self.officer).search(domain)
        self.assertIn(self.employee, found)
        self.assertNotIn(registered, found)
        self.assertNotIn(exempt, found)
        search = self.env['hr.employee'].with_user(self.officer).get_views([(False, 'search')])
        self.assertIn('nfc_face_not_registered', search['views']['search']['arch'])
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceEmployee` → all seven tests fail (`Invalid field 'nfc_face_template'`, no `nfc_face_status`, no `action_nfc_face_reset`).

- [ ] **Step 3: Implement** — replace `nfc_attendance/models/hr_employee.py` with:

```python
from odoo import api, fields, models
from odoo.exceptions import AccessError

NFC_OFFICER = 'hr_attendance.group_hr_attendance_officer'
NFC_ADMIN = 'hr_attendance.group_hr_attendance_manager'
CHECKIN_METHODS = [
    ('card', "Card"),
    ('card_or_gps', "Card or GPS"),
    ('anywhere', "Anywhere"),
]
FACE_STATUSES = [
    ('off', "Off"),
    ('exempt', "Exempt"),
    ('not_registered', "Not registered"),
    ('registered', "Registered"),
]
# Written only by the app's registration (nfc.attendance.api) and cleared by Reset Face / archiving.
FACE_FIELDS = ('nfc_face_template', 'nfc_face_photo', 'nfc_face_registered_at', 'nfc_face_consent_at',
               'nfc_face_consent_app')


class HrEmployee(models.Model):
    _inherit = 'hr.employee'

    # Own prefetch group: an attendance officer without HR rights reads employees through
    # hr.employee.public, which does not have these columns; prefetching them with `name`
    # (the default group) would refuse every `employee.name` read for that officer.
    nfc_failed_pin_count = fields.Integer(
        string="Failed NFC PIN Attempts", default=0, copy=False, groups=NFC_OFFICER, prefetch='nfc_login')
    nfc_locked_until = fields.Datetime(
        string="NFC Login Locked Until", copy=False, groups=NFC_OFFICER, prefetch='nfc_login')
    nfc_is_locked = fields.Boolean(string="NFC Login Locked", compute='_compute_nfc_is_locked', groups=NFC_OFFICER)
    nfc_token_ids = fields.One2many('nfc.attendance.token', 'employee_id', string="NFC App Logins", groups=NFC_OFFICER)
    nfc_device_ids = fields.One2many('nfc.attendance.device', 'employee_id', string="NFC App Phones", groups=NFC_OFFICER)
    nfc_checkin_method = fields.Selection(
        CHECKIN_METHODS, string="Check-in Method", required=True, default='card',
        groups=NFC_OFFICER, prefetch='nfc_login',
        help="Card: tap a site's NFC card. Card or GPS: also the app's Check in button inside any site's "
             "radius. Anywhere: the button works everywhere; the location is recorded.")

    # Face check (face check spec §3.2). The template never leaves this database: system only, in
    # no view and no API answer.
    nfc_face_template = fields.Binary(
        string="Face Template", attachment=False, copy=False, readonly=True, prefetch=False,
        groups='base.group_system')
    nfc_face_photo = fields.Image(
        string="Registered Face", max_width=640, max_height=640, copy=False, readonly=True,
        groups=NFC_OFFICER, help="The first photo the employee registered in the app.")
    nfc_face_registered_at = fields.Datetime(
        string="Face Registered On", copy=False, readonly=True, groups=NFC_OFFICER, prefetch='nfc_face')
    nfc_face_consent_at = fields.Datetime(
        string="Face Check Consent On", copy=False, readonly=True, groups=NFC_OFFICER, prefetch='nfc_face')
    nfc_face_consent_app = fields.Char(
        string="Consent App Version", copy=False, readonly=True, groups=NFC_OFFICER, prefetch='nfc_face')
    nfc_face_exempt = fields.Boolean(
        string="Exempt from Face Check", copy=False, groups=NFC_OFFICER, prefetch='nfc_face',
        help="This employee checks in without face check (for example a face covering or a medical reason).")
    nfc_face_status = fields.Selection(
        FACE_STATUSES, string="Face Check Status", compute='_compute_nfc_face_status', groups=NFC_OFFICER)

    @api.depends('nfc_locked_until')
    def _compute_nfc_is_locked(self):
        now = fields.Datetime.now()
        for employee in self:
            employee.nfc_is_locked = bool(employee.nfc_locked_until and employee.nfc_locked_until > now)

    @api.depends('company_id.nfc_face_check', 'nfc_face_exempt', 'nfc_face_registered_at')
    def _compute_nfc_face_status(self):
        for employee in self:
            if not employee.company_id.nfc_face_check:
                employee.nfc_face_status = 'off'
            elif employee.nfc_face_exempt:
                employee.nfc_face_status = 'exempt'
            elif employee.nfc_face_registered_at:
                employee.nfc_face_status = 'registered'
            else:
                employee.nfc_face_status = 'not_registered'

    def write(self, vals):
        if 'nfc_checkin_method' in vals and not self.env.su:
            self._nfc_check_officer(self.env._("Only attendance officers can change the check-in method."))
        if not self.env.su:
            if 'nfc_face_exempt' in vals:
                self._nfc_check_face_admin()
            if set(FACE_FIELDS) & set(vals):
                raise AccessError(self.env._("A face is registered in the TapIn360 app. Use Reset Face to delete it."))
        result = super().write(vals)
        if 'active' in vals and not vals['active']:
            self.sudo()._nfc_face_clear()   # D8: the face goes when the employee leaves
        return result

    @api.model
    def fields_get(self, allfields=None, attributes=None):
        """Exempt is read-only for whoever may not change it (the web client then shows it greyed)."""
        result = super().fields_get(allfields, attributes)
        exempt = result.get('nfc_face_exempt')
        if exempt and 'readonly' in exempt and not self._nfc_face_admin():
            exempt['readonly'] = True
        return result

    def _nfc_check_officer(self, message=None):
        """All attendance officers may unlock; restricted officers only their own employees."""
        if self.env.su or self.env.user.has_group('hr_attendance.group_hr_attendance_user'):
            return
        if self.env.user.has_group(NFC_OFFICER) and all(
                employee.sudo().attendance_manager_id == self.env.user for employee in self):
            return
        raise AccessError(message or self.env._("Only attendance officers can unlock the NFC app login."))

    def _nfc_face_admin(self):
        """Who may reset a face and exempt an employee (tapin_tenant narrows it)."""
        return self.env.su or self.env.user.has_group(NFC_ADMIN)

    def _nfc_check_face_admin(self, message=None):
        if not self._nfc_face_admin():
            raise AccessError(message or self.env._(
                "Only attendance administrators can reset a face or exempt an employee from face check."))

    def _nfc_face_clear(self):
        """Delete the registered face (template, photo, registration and consent)."""
        self.write(dict.fromkeys(FACE_FIELDS, False))

    def action_nfc_unlock(self):
        self._nfc_check_officer()
        self.sudo().write({'nfc_failed_pin_count': 0, 'nfc_locked_until': False})
        return True

    def action_nfc_face_reset(self):
        """Reset Face: the employee registers again at the next check-in."""
        self._nfc_check_face_admin()
        self.sudo()._nfc_face_clear()
        return True
```

Notes: `nfc_face_template` is `base.group_system` only, `attachment=False` (a 512-byte column), `prefetch=False`, read-only, in no view; the other face fields are for attendance officers in their own prefetch group (same reason as the existing `nfc_login` group). Every face field has `copy=False`. Only superuser code writes them (registration, Reset Face, archiving); anyone else gets "Use Reset Face".

- [ ] **Step 4: Views** — in `nfc_attendance/views/hr_employee_views.xml`, the Face Check section of the NFC App page (after the PIN lock group, so `tapin_tenant`'s `//page[@name='nfc_app']/group` still finds the first group):

Replace:

```xml
                        <div colspan="2" class="text-muted">
                            The app logs in with the Badge ID and PIN of this employee (Settings tab).
                            Five wrong PINs in a row lock the app login for 15 minutes.
                        </div>
                    </group>
```

with:

```xml
                        <div colspan="2" class="text-muted">
                            The app logs in with the Badge ID and PIN of this employee (Settings tab).
                            Five wrong PINs in a row lock the app login for 15 minutes.
                        </div>
                    </group>
                    <separator string="Face Check"/>
                    <group name="nfc_face">
                        <group name="nfc_face_state">
                            <field name="nfc_face_status" widget="badge"
                                   decoration-success="nfc_face_status == 'registered'"
                                   decoration-warning="nfc_face_status == 'not_registered'"
                                   decoration-info="nfc_face_status == 'exempt'"/>
                            <field name="nfc_face_exempt"/>
                            <field name="nfc_face_registered_at" invisible="not nfc_face_registered_at"/>
                            <field name="nfc_face_consent_at" invisible="not nfc_face_consent_at"/>
                            <field name="nfc_face_consent_app" invisible="not nfc_face_consent_app"/>
                            <div colspan="2" invisible="not nfc_face_registered_at" groups="hr_attendance.group_hr_attendance_manager">
                                <button name="action_nfc_face_reset" type="object" string="Reset Face" icon="fa-trash"
                                        class="btn-secondary"
                                        confirm="Delete this face? The employee registers again at the next check-in."/>
                            </div>
                        </group>
                        <group name="nfc_face_picture">
                            <field name="nfc_face_photo" widget="image" options="{'size': [0, 180]}" nolabel="1"
                                   colspan="2" invisible="not nfc_face_photo"/>
                        </group>
                        <div colspan="2" class="text-muted">
                            With Face check on (Settings), the employee registers their face once in the app and
                            every check-in photo must match it. Reset Face deletes it; the employee then registers
                            again. Archiving the employee deletes it too.
                        </div>
                    </group>
```

The list column:

Replace:

```xml
                <field name="nfc_checkin_method" optional="show" groups="hr_attendance.group_hr_attendance_officer"/>
```

with:

```xml
                <field name="nfc_checkin_method" optional="show" groups="hr_attendance.group_hr_attendance_officer"/>
                <field name="nfc_face_status" optional="show" groups="hr_attendance.group_hr_attendance_officer"
                       widget="badge" decoration-success="nfc_face_status == 'registered'"
                       decoration-warning="nfc_face_status == 'not_registered'"
                       decoration-info="nfc_face_status == 'exempt'"/>
```

The "Face not registered" filter (a new record before the Employees action):

Replace:

```xml
    <!-- Attendances > Management > Employees.
```

with:

```xml
    <record id="hr_employee_view_search_nfc_attendance" model="ir.ui.view">
        <field name="name">hr.employee.search.nfc.attendance</field>
        <field name="model">hr.employee</field>
        <field name="inherit_id" ref="hr.view_employee_filter"/>
        <field name="arch" type="xml">
            <filter name="permanent_contract" position="before">
                <filter name="nfc_face_not_registered" string="Face not registered"
                        groups="hr_attendance.group_hr_attendance_officer"
                        domain="[('company_id.nfc_face_check', '=', True), ('nfc_face_exempt', '=', False), ('nfc_face_registered_at', '=', False)]"/>
                <separator/>
            </filter>
        </field>
    </record>

    <!-- Attendances > Management > Employees.
```

- [ ] **Step 5: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceEmployee,/nfc_attendance:TestCheckinMethodField,/nfc_attendance:TestAccess` → `0 failed, 0 error(s)`.

- [ ] **Checkpoint:** `$PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_client --no-http` → `env['ir.ui.view'].search([('model', '=', 'hr.employee')]).filtered(lambda v: 'nfc_face_template' in (v.arch_db or ''))` → empty recordset (the template is in no view). No commit.

### Task O4: What is recorded — tap face fields, Mark Reviewed, tap form, Face review filters

**Files:**
- Modify: `nfc_attendance/models/nfc_punch.py`, `nfc_attendance/models/hr_attendance.py`, `nfc_attendance/views/nfc_punch_views.xml`, `nfc_attendance/views/hr_attendance_views.xml`
- Test: append to `nfc_attendance/tests/test_face_hr.py`

- [ ] **Step 1: Write the failing test** — append to `nfc_attendance/tests/test_face_hr.py` (its last method, `test_dashboard_count`, comes in Task O5):

```python
@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFaceReview(FakeEngineMixin, TransactionCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.officer = new_test_user(
            cls.env, 'face_rev_off', groups='base.group_user,hr_attendance.group_hr_attendance_user')
        cls.restricted = new_test_user(
            cls.env, 'face_rev_rst', groups='base.group_user,hr_attendance.group_hr_attendance_officer')
        cls.basic = new_test_user(cls.env, 'face_rev_usr', groups='base.group_user')
        cls.managed = cls.env['hr.employee'].create({'name': 'Managed', 'attendance_manager_id': cls.restricted.id})
        cls.other = cls.env['hr.employee'].create({'name': 'Other'})
        register_face(cls.managed)
        attendances = cls.env['hr.attendance']
        cls.attendance = attendances.create({'employee_id': cls.managed.id,
                                             'check_in': fields.Datetime.now() - timedelta(hours=2)})
        cls.clean = attendances.create({'employee_id': cls.other.id,
                                        'check_in': fields.Datetime.now() - timedelta(hours=3)})
        punches = cls.env['nfc.attendance.punch']
        common = {'company_id': cls.env.company.id, 'result': 'check_in', 'face_result': 'mismatch'}
        cls.flagged = punches.create(dict(common, employee_id=cls.managed.id, face_review=True,
                                          attendance_id=cls.attendance.id, face_score=0.12))
        cls.other_flagged = punches.create(dict(common, employee_id=cls.other.id, face_review=True))
        punches.create(dict(common, employee_id=cls.other.id, face_result='match', attendance_id=cls.clean.id))

    def test_mark_reviewed(self):
        self.flagged.with_user(self.restricted).action_face_mark_reviewed()
        self.assertRecordValues(self.flagged, [{'face_review': False, 'face_reviewed_by': self.restricted.id}])
        self.assertTrue(self.flagged.face_reviewed_at)
        with self.assertRaises(AccessError):      # not one of his employees
            self.other_flagged.with_user(self.restricted).action_face_mark_reviewed()
        with self.assertRaises(AccessError):
            self.other_flagged.with_user(self.basic).action_face_mark_reviewed()
        self.other_flagged.with_user(self.officer).action_face_mark_reviewed()
        self.assertFalse(self.other_flagged.face_review)

    def test_attendance_filter(self):
        found = self.env['hr.attendance'].with_user(self.officer).search([('nfc_punch_ids.face_review', '=', True)])
        self.assertEqual(found, self.attendance)
        attendances = self.env['hr.attendance'].with_user(self.officer)
        for xmlid in ('hr_attendance.hr_attendance_view_filter', 'hr_attendance.hr_attendance_management_view_filter'):
            with self.subTest(view=xmlid):
                search = attendances.get_views([(self.env.ref(xmlid).id, 'search')])
                self.assertIn('nfc_face_review', search['views']['search']['arch'])

    def test_tap_form_shows_both_photos(self):
        punch = self.flagged.with_user(self.officer)
        self.assertEqual(bytes(punch.face_reference), bytes(self.managed.sudo().nfc_face_photo))
        arch = self.env['nfc.attendance.punch'].with_user(self.officer).get_views([(False, 'form')])
        form = arch['views']['form']['arch']
        for name in ('name="photo"', 'name="face_reference"', 'name="face_score"', 'action_face_mark_reviewed'):
            self.assertIn(name, form)
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceReview` → ERROR in `setUpClass` (`Invalid field 'face_result' on model 'nfc.attendance.punch'`).

- [ ] **Step 3: Implement the tap fields** — in `nfc_attendance/models/nfc_punch.py`:

Replace:

```python
from odoo import api, fields, models
```

with:

```python
from odoo import api, fields, models
from odoo.exceptions import AccessError
```

Replace:

```python
    ('no_sites', 'No sites'),
]
```

with:

```python
    ('no_sites', 'No sites'),
    ('update_app', 'App update needed'),
    ('face_registration_required', 'Face not registered'),
    ('face_mismatch', 'Face mismatch'),
]
FACE_RESULTS = [
    ('none', "No face check"),
    ('match', "Match"),
    ('mismatch', "No match"),
    ('no_face', "No face found"),
    ('skipped', "Skipped"),
]
```

Replace:

```python
    response_status = fields.Integer()
```

with:

```python
    # Face check (face check spec §3.3)
    face_result = fields.Selection(
        FACE_RESULTS, string="Face Check", default='none',
        help="Skipped: queued on the phone before Face check was switched on.")
    face_score = fields.Float(
        string="Face Score", digits=(4, 3), aggregator=None,
        help="Similarity of the tap photo with the registered face, -1 to 1 (a match from 0.363).")
    face_review = fields.Boolean(
        string="Face Review", index=True,
        help="The face did not match, and the tap was saved for HR to check.")
    face_reviewed_by = fields.Many2one('res.users', string="Face Reviewed By", readonly=True)
    face_reviewed_at = fields.Datetime(string="Face Reviewed On", readonly=True)
    face_reference = fields.Image(related='employee_id.nfc_face_photo', string="Registered Face",
                                  groups='hr_attendance.group_hr_attendance_officer')
    response_status = fields.Integer()
```

Replace:

```python
            punch.display_name = f"{punch.employee_id.name or '?'} - {result_labels.get(punch.result, '')}"
```

with:

```python
            punch.display_name = f"{punch.employee_id.name or '?'} - {result_labels.get(punch.result, '')}"

    def action_face_mark_reviewed(self):
        """Mark reviewed: HR looked at the photos. If it was someone else, HR corrects or deletes the
        attendance as usual."""
        if not (self.env.su or self.env.user.has_group('hr_attendance.group_hr_attendance_officer')):
            raise AccessError(self.env._("Only attendance officers can review taps."))
        self.check_access('read')
        self.sudo().filtered('face_review').write({
            'face_review': False,
            'face_reviewed_by': self.env.user.id,
            'face_reviewed_at': fields.Datetime.now(),
        })
        return True
```

(`face_reference` is a related field, computed as superuser: officers without HR rights see the registered face on the tap.) In `nfc_attendance/models/hr_attendance.py`:

Replace:

```python
    nfc_offline = fields.Boolean(
```

with:

```python
    nfc_punch_ids = fields.One2many(
        'nfc.attendance.punch', 'attendance_id', string="NFC Taps", readonly=True,
        groups='hr_attendance.group_hr_attendance_officer')
    nfc_offline = fields.Boolean(
```

- [ ] **Step 4: Tap views** — in `nfc_attendance/views/nfc_punch_views.xml`, the list:

Replace:

```xml
            <list string="NFC Taps" create="0" edit="0" delete="0" decoration-danger="result == 'rejected'">
```

with:

```xml
            <list string="NFC Taps" create="0" edit="0" delete="0" decoration-danger="result == 'rejected'"
                  decoration-warning="face_review">
```

Replace:

```xml
                <field name="offline" optional="show"/>
                <field name="tapped_at" optional="hide"/>
```

with:

```xml
                <field name="offline" optional="show"/>
                <field name="face_result" optional="hide"/>
                <field name="face_review" optional="show"/>
                <field name="tapped_at" optional="hide"/>
```

the form (header button, both photos side by side, a Face Check group):

Replace:

```xml
            <form string="NFC Tap" create="0" edit="0" delete="0">
                <sheet>
                    <field name="photo" widget="image" class="oe_avatar" options="{'size': [0, 180]}" invisible="not photo"/>
```

with:

```xml
            <form string="NFC Tap" create="0" edit="0" delete="0">
                <header>
                    <button name="action_face_mark_reviewed" type="object" string="Mark Reviewed" class="btn-primary"
                            invisible="not face_review"/>
                </header>
                <sheet>
                    <div class="d-flex flex-wrap gap-4 mb-3" invisible="not photo and not face_reference">
                        <div invisible="not photo">
                            <div class="text-muted small">Tap photo</div>
                            <field name="photo" widget="image" options="{'size': [0, 180]}"/>
                        </div>
                        <div invisible="face_result in ('none', 'skipped') or not face_reference">
                            <div class="text-muted small">Registered face</div>
                            <field name="face_reference" widget="image" options="{'size': [0, 180]}"/>
                        </div>
                    </div>
```

Replace:

```xml
                        <group name="phone" string="Phone">
```

with:

```xml
                        <group name="face" string="Face Check" invisible="face_result == 'none'">
                            <field name="face_result"/>
                            <field name="face_score" invisible="face_result not in ('match', 'mismatch')"/>
                            <field name="face_review" invisible="not face_review"/>
                            <field name="face_reviewed_by" invisible="not face_reviewed_by"/>
                            <field name="face_reviewed_at" invisible="not face_reviewed_at"/>
                        </group>
                        <group name="phone" string="Phone">
```

and the search filter:

Replace:

```xml
                <filter name="offline" string="Offline" domain="[('offline', '=', True)]"/>
```

with:

```xml
                <filter name="offline" string="Offline" domain="[('offline', '=', True)]"/>
                <filter name="face_review" string="Face review" domain="[('face_review', '=', True)]"/>
```

- [ ] **Step 5: Attendances filters** — both stock search views (Analysis uses `hr_attendance_view_filter`, Management uses `hr_attendance_management_view_filter`). In `nfc_attendance/views/hr_attendance_views.xml`, before the list inheritance:

Replace:

```xml
    <record id="hr_attendance_view_list_nfc_attendance" model="ir.ui.view">
```

with:

```xml
    <record id="hr_attendance_view_search_nfc_attendance" model="ir.ui.view">
        <field name="name">hr.attendance.search.nfc.attendance</field>
        <field name="model">hr.attendance</field>
        <field name="inherit_id" ref="hr_attendance.hr_attendance_view_filter"/>
        <field name="arch" type="xml">
            <filter name="auto_check" position="after">
                <filter name="nfc_face_review" string="Face review" groups="hr_attendance.group_hr_attendance_officer"
                        domain="[('nfc_punch_ids.face_review', '=', True)]"/>
            </filter>
        </field>
    </record>

    <record id="hr_attendance_management_view_search_nfc_attendance" model="ir.ui.view">
        <field name="name">hr.attendance.management.search.nfc.attendance</field>
        <field name="model">hr.attendance</field>
        <field name="inherit_id" ref="hr_attendance.hr_attendance_management_view_filter"/>
        <field name="arch" type="xml">
            <filter name="state_refused" position="after">
                <separator/>
                <filter name="nfc_face_review" string="Face review" groups="hr_attendance.group_hr_attendance_officer"
                        domain="[('nfc_punch_ids.face_review', '=', True)]"/>
            </filter>
        </field>
    </record>

    <record id="hr_attendance_view_list_nfc_attendance" model="ir.ui.view">
```

- [ ] **Step 6: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceReview,/nfc_attendance:TestPhoto,/nfc_attendance:TestAccess` → `0 failed, 0 error(s)` (TestPhoto still finds `name="photo"` in the tap list and form).

- [ ] **Checkpoint:** no commit.

### Task O5: Dashboard — number of taps waiting for face review

**Files:**
- Modify: `nfc_attendance/models/nfc_dashboard.py`, `nfc_attendance/static/src/dashboard/attendance_dashboard.js`, `nfc_attendance/static/src/dashboard/attendance_dashboard.scss`
- Test: append to `nfc_attendance/tests/test_face_hr.py`; modify `nfc_attendance/tests/test_dashboard.py`, `nfc_attendance/static/tests/attendance_dashboard.test.js`

- [ ] **Step 1: Write the failing tests** — append to `nfc_attendance/tests/test_face_hr.py` (inside `TestFaceReview`, its last method):

```python
    def test_dashboard_count(self):
        dashboard = self.env['nfc.attendance.dashboard']
        self.assertEqual(dashboard.with_user(self.officer).get_data()['kpis']['face_review'], 2)
        self.assertEqual(dashboard.with_user(self.restricted).get_data()['kpis']['face_review'], 1)
```

The two existing whole-`kpis` comparisons in `nfc_attendance/tests/test_dashboard.py` gain the key:

Replace:

```python
            'refused_taps': 4,
        })
```

with:

```python
            'refused_taps': 4,
            'face_review': 0,
        })
```

Replace:

```python
                                        'avg_hours_per_day': 7.5, 'refused_taps': 2})
```

with:

```python
                                        'avg_hours_per_day': 7.5, 'refused_taps': 2, 'face_review': 0})
```

HOOT (`nfc_attendance/static/tests/attendance_dashboard.test.js`, a new test before the filters test; the existing first test keeps its 5 tiles because its data has no `face_review`):

Replace:

```javascript
    test("filters reload the data; a department narrows the employees", async () => {
```

with:

```javascript
    test("Face review tile: the taps waiting for HR, only when there are some", async () => {
        onRpc("nfc.attendance.dashboard", "get_data", ({ args }) => {
            const data = dashboardData(args[0]);
            data.kpis.face_review = 3;
            return data;
        });
        await openDashboard();
        expect(".o_nfc_dash_kpi").toHaveCount(6);
        expect(".o_nfc_dash_kpi[data-kpi=face_review]").toHaveClass("o_nfc_dash_kpi_warning");
        expect(".o_nfc_dash_kpi[data-kpi=face_review] .o_nfc_dash_kpi_value").toHaveText("3");
        expect(".o_nfc_dash_kpi[data-kpi=face_review] .o_nfc_dash_kpi_label").toHaveText("Face review");
    });

    test("filters reload the data; a department narrows the employees", async () => {
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance` → `TestFaceReview.test_dashboard_count` ERROR `KeyError: 'face_review'`, `TestDashboard.test_kpis_and_summary` and `TestDashboardAccess.test_restricted_officer_sees_managed_employees_only` FAIL (dict without `face_review`).

- [ ] **Step 3: Implement** — in `nfc_attendance/models/nfc_dashboard.py`:

Replace:

```python
            'refused_taps': self.env['nfc.attendance.punch'].search_count(self._refused_domain(filters)),
        }
```

with:

```python
            'refused_taps': self.env['nfc.attendance.punch'].search_count(self._refused_domain(filters)),
            # Face check: taps waiting for HR, whatever the filters (they wait until Mark reviewed).
            'face_review': self.env['nfc.attendance.punch'].search_count([('face_review', '=', True)]),
        }
```

In `nfc_attendance/static/src/dashboard/attendance_dashboard.js` (the Excel and PDF exports list their KPIs by name and do not change):

Replace:

```javascript
    get kpiCards() {
        const kpis = this.data.kpis;
        return [
```

with:

```javascript
    get kpiCards() {
        const kpis = this.data.kpis;
        const cards = [
```

Replace:

```javascript
                value: this.integer(kpis.refused_taps),
                warning: kpis.refused_taps > 0,
            },
        ];
    }
```

with:

```javascript
                value: this.integer(kpis.refused_taps),
                warning: kpis.refused_taps > 0,
            },
        ];
        if (kpis.face_review) {
            cards.push({
                key: "face_review",
                icon: "visibility",
                label: _t("Face review"),
                value: this.integer(kpis.face_review),
                warning: true,
            });
        }
        return cards;
    }
```

In `nfc_attendance/static/src/dashboard/attendance_dashboard.scss` (six tiles on one row on wide screens):

Replace:

```scss
        @include media-breakpoint-up(xl) {
            grid-template-columns: repeat(5, minmax(0, 1fr));
        }
    }
```

with:

```scss
        @include media-breakpoint-up(xl) {
            grid-template-columns: repeat(5, minmax(0, 1fr));

            &:has(> .o_nfc_dash_kpi:nth-child(6)) {
                grid-template-columns: repeat(6, minmax(0, 1fr));
            }
        }
    }
```

(`visibility` is one of the Material Symbols icons the backend font subset ships.)

- [ ] **Step 4: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance` (the whole module) → `0 failed, 0 error(s)`. `TestDashboardHoot` is skipped here (`websocket-client` not installed); where Chrome and `websocket-client` exist it must pass with the new test.

- [ ] **Checkpoint:** no commit.

### Task O6: Login and status — `settings.face_check`

**Files:**
- Modify: `nfc_attendance/models/nfc_api.py` (`_nfc_settings`, new `_nfc_face_required`)
- Test: create `nfc_attendance/tests/test_face_punch.py`; modify `nfc_attendance/tests/__init__.py`, `test_login.py`, `test_status_logout.py`, `test_photo.py`, `test_checkin_methods.py`

- [ ] **Step 1: Write the failing test** — create `nfc_attendance/tests/test_face_punch.py` (its imports already cover Task O7's class):

```python
"""Face check at check-in (face check spec §3.4, API contract §1): POST /punch."""
import json
from datetime import timedelta

from odoo.tests import tagged
from odoo.tools import mute_logger

from .face_common import FaceCase, face_photo, register_face

ARABIC = r'[\u0600-\u06FF]'
MISMATCH = "Your face doesn't match. Face the camera in good light and try again."
NO_FACE = "No face found in the photo. Face the camera and try again."
REVIEW = "Your face didn't match: sent to HR for review."


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFaceSettingsApi(FaceCase):
    """settings.face_check of /login and /status (contract §1)."""

    def test_login_and_status(self):
        settings = self.login().json()['settings']
        self.assertEqual(settings['face_check'], {'required': True, 'registered': False})
        self.assertTrue(settings['photo_required'])
        register_face(self.employee)
        token = self.get_token(device_id='device-2')
        status = self.api('GET', 'status', token=token).json()['settings']
        self.assertEqual(status['face_check'], {'required': True, 'registered': True})
        self.employee.nfc_face_exempt = True
        status = self.api('GET', 'status', token=token).json()['settings']
        self.assertEqual(status['face_check'], {'required': False, 'registered': True})
        self.company.nfc_face_check = False
        settings = self.login(device_id='device-3').json()['settings']
        self.assertEqual(settings['face_check'], {'required': False, 'registered': True})
```

Replace:

```python
from . import test_face_hr
```

with:

```python
from . import test_face_hr
from . import test_face_punch
```

The existing whole-`settings` comparisons gain `face_check` (contract §1: always sent by this server). `nfc_attendance/tests/test_login.py`, two places:

Replace:

```python
        self.assertEqual(body['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                            'checkin_method': 'card', 'sites': []})
```

with:

```python
        self.assertEqual(body['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                            'checkin_method': 'card', 'sites': [],
                                            'face_check': {'required': False, 'registered': False}})
```

Replace:

```python
        self.assertEqual(self.login().json()['settings'], {'punch_mode': 'manual', 'photo_required': True,
                                                           'checkin_method': 'card', 'sites': []})
```

with:

```python
        self.assertEqual(self.login().json()['settings'], {'punch_mode': 'manual', 'photo_required': True,
                                                           'checkin_method': 'card', 'sites': [],
                                                           'face_check': {'required': False, 'registered': False}})
```

`nfc_attendance/tests/test_status_logout.py`:

Replace:

```python
        self.assertEqual(body['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                            'checkin_method': 'card', 'sites': []})
```

with:

```python
        self.assertEqual(body['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                            'checkin_method': 'card', 'sites': [],
                                            'face_check': {'required': False, 'registered': False}})
```

`nfc_attendance/tests/test_photo.py`:

Replace:

```python
        self.assertEqual(status['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                              'checkin_method': 'card', 'sites': []})
```

with:

```python
        self.assertEqual(status['settings'], {'punch_mode': 'auto', 'photo_required': True,
                                              'checkin_method': 'card', 'sites': [],
                                              'face_check': {'required': False, 'registered': False}})
```

`nfc_attendance/tests/test_checkin_methods.py`:

Replace:

```python
        self.assertEqual(settings, {'punch_mode': 'auto', 'photo_required': True,
                                    'checkin_method': 'card', 'sites': []})
```

with:

```python
        self.assertEqual(settings, {'punch_mode': 'auto', 'photo_required': True,
                                    'checkin_method': 'card', 'sites': [],
                                    'face_check': {'required': False, 'registered': False}})
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceSettingsApi,/nfc_attendance:TestLogin,/nfc_attendance:TestStatusLogout,/nfc_attendance:TestPhoto,/nfc_attendance:TestCheckinSettings` → `KeyError: 'face_check'` and five dict comparisons FAIL.

- [ ] **Step 3: Implement** — in `nfc_attendance/models/nfc_api.py`:

Replace:

```python
    def _nfc_settings(self, employee):
        """`settings` of /login and /status. ``sites`` (never card UIDs) only for a button method."""
        company = employee.company_id
        method = employee.nfc_checkin_method
        return {
            'punch_mode': company.nfc_punch_mode,
            'photo_required': company.nfc_photo_required,
            'checkin_method': method,
```

with:

```python
    def _nfc_settings(self, employee):
        """`settings` of /login and /status. ``sites`` (never card UIDs) only for a button method."""
        company = employee.company_id
        method = employee.nfc_checkin_method
        face_required = self._nfc_face_required(employee)
        return {
            'punch_mode': company.nfc_punch_mode,
            'photo_required': company.nfc_photo_required or face_required,
            'face_check': {'required': face_required, 'registered': bool(employee.nfc_face_registered_at)},
            'checkin_method': method,
```

and a new section before `_nfc_location_error` (Tasks O7 and O8 add to it):

Replace:

```python
    def _nfc_location_error(self, tap):
```

with:

```python
    # ------------------------------------------------------------ face check

    @staticmethod
    def _nfc_face_required(employee):
        """Face check applies: the company switch is on and the employee is not exempt."""
        return bool(employee.company_id.nfc_face_check and not employee.nfc_face_exempt)

    def _nfc_location_error(self, tap):
```

(`tapin_tenant/models/nfc_api.py` does not override `_nfc_settings`: `grep -rn _nfc_settings $CLIENT` lists only `nfc_attendance`.)

- [ ] **Step 4: Run, expect success:** the same command → `0 failed, 0 error(s)`.

- [ ] **Checkpoint:** no commit.

### Task O7: Face check at `POST /punch` (step 8b, just before recording)

**Files:**
- Modify: `nfc_attendance/models/nfc_api.py` (imports, constants, `_nfc_parse_punch`, `_nfc_punch` steps 8b and 9, `_nfc_face_threshold`, `_nfc_face_check`)
- Test: append to `nfc_attendance/tests/test_face_punch.py`

- [ ] **Step 1: Write the failing test** — append to `nfc_attendance/tests/test_face_punch.py`:

```python
@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFacePunch(FaceCase):

    def setUp(self):
        super().setUp()
        register_face(self.employee)
        self.token = self.get_token()

    def test_match_is_recorded(self):
        response = self.face_punch(self.token)
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(body['result'], 'check_in')
        self.assertNotIn('face_review', body)
        self.assertRegex(body['message'], r'^Checked in at \d\d:\d\d — Head Office$')
        self.assertRecordValues(self.punches(), [{
            'result': 'check_in', 'face_result': 'match', 'face_review': False}])
        self.assertAlmostEqual(self.punches().face_score, 1.0, places=3)
        self.assertTrue(self.attendances())

    def test_blink_false_is_not_refused(self):
        response = self.face_punch(self.token, blink=False)
        self.assertEqual(response.json().get('result'), 'check_in', response.text)

    def test_old_app_must_update(self):
        error = self.assertError(self.punch(self.token, photo=face_photo('owner')), 422, 'update_app')
        self.assertEqual(error['message'], "Update the TapIn360 app to check in.")
        error = self.assertError(self.punch(self.token, lang='ar', photo=face_photo('owner')), 422, 'update_app')
        self.assertRegex(error['message'], ARABIC)
        self.assertFalse(self.attendances())

    def test_not_registered(self):
        self.employee.sudo().nfc_face_template = False
        error = self.assertError(self.face_punch(self.token), 409, 'face_registration_required')
        self.assertEqual(error['message'], "Register your face to check in.")
        self.assertEqual(self.punches().reject_code, 'face_registration_required')

    def test_two_refusals_then_saved_for_review(self):
        payload = self.payload(photo=face_photo('colleague'), face={'blink': True})
        first = self.api('POST', 'punch', payload, token=self.token)
        error = self.assertError(first, 422, 'face_mismatch')
        self.assertEqual((error['message'], error['tries_left']), (MISMATCH, 1))
        # same tap again with a new photo (same client_uuid): checked again, not replayed
        payload['photo']['data'] = self.payload(photo=face_photo('colleague'))['photo']['data']
        error = self.assertError(self.api('POST', 'punch', payload, token=self.token), 422, 'face_mismatch')
        self.assertEqual(error['tries_left'], 0)
        rows = self.punches()
        self.assertRecordValues(rows, [
            {'result': 'rejected', 'reject_code': 'face_mismatch', 'face_result': 'mismatch', 'client_uuid': False},
        ] * 2)
        self.assertTrue(all(rows.sudo().mapped('photo')), "refused taps keep the photo as evidence")
        third = self.api('POST', 'punch', payload, token=self.token)
        self.assertEqual(third.status_code, 200, third.text)
        body = third.json()
        self.assertTrue(body['face_review'])
        self.assertRegex(body['message'], r'^Checked in at \d\d:\d\d — Head Office\n' + REVIEW + '$')
        saved = self.punches()[-1]
        self.assertRecordValues(saved, [{'result': 'check_in', 'face_result': 'mismatch', 'face_review': True,
                                         'client_uuid': payload['client_uuid']}])
        self.assertEqual(saved.attendance_id, self.attendances())
        # a replay of the saved tap gets the same answer
        replay = self.api('POST', 'punch', payload, token=self.token)
        self.assertEqual(replay.json(), body)

    def test_no_face_found(self):
        error = self.assertError(self.face_punch(self.token, person=None), 422, 'face_mismatch')
        self.assertEqual((error['message'], error['tries_left']), (NO_FACE, 1))
        self.assertEqual(self.punches().face_result, 'no_face')
        error = self.assertError(self.face_punch(self.token, person=None, lang='ar'), 422, 'face_mismatch')
        self.assertRegex(error['message'], ARABIC)
        response = self.face_punch(self.token, person=None)
        self.assertTrue(response.json().get('face_review'), response.text)

    def test_refusals_older_than_ten_minutes_do_not_count(self):
        self.assertError(self.face_punch(self.token, person='colleague'), 422, 'face_mismatch')
        self.assertError(self.face_punch(self.token, person='colleague'), 422, 'face_mismatch')
        self.punches().write({'received_at': self.now_utc() - timedelta(minutes=11)})
        error = self.assertError(self.face_punch(self.token, person='colleague'), 422, 'face_mismatch')
        self.assertEqual(error['tries_left'], 1)

    def test_other_refusals_do_not_count_as_face_tries(self):
        """The face is checked last: a tap refused before (here: too soon) is not a face try."""
        self.open_attendance(hours_ago=0)        # checked in just now -> too_soon
        for _attempt in range(3):
            self.assertError(self.face_punch(self.token, person='colleague'), 422, 'too_soon')
        self.assertEqual(set(self.punches().mapped('face_result')), {'none'})

    def test_offline_mismatch_is_saved_for_review(self):
        tapped = self.now_utc() - timedelta(hours=1)
        self.company.nfc_face_check_since = tapped - timedelta(hours=1)
        response = self.face_punch(self.token, person='colleague', offline=True, tapped_at=tapped)
        self.assertEqual(response.status_code, 200, response.text)
        self.assertTrue(response.json()['face_review'])
        self.assertRecordValues(self.punches(), [{'face_result': 'mismatch', 'face_review': True}])

    def test_offline_old_app_or_unregistered_is_saved_for_review(self):
        """D7: an offline tap is never refused for the face, even from an old app (no face object)
        or from an employee who has not registered yet: saved, Face review, nothing compared."""
        self.company.nfc_min_gap_seconds = 0
        self.company.nfc_face_check_since = self.now_utc() - timedelta(hours=3)
        tapped = self.now_utc() - timedelta(hours=2)
        response = self.punch(self.token, photo=face_photo('colleague'), offline=True, tapped_at=tapped)
        self.assertEqual(response.status_code, 200, response.text)
        self.employee.sudo().nfc_face_template = False
        response = self.face_punch(self.token, offline=True, tapped_at=tapped + timedelta(minutes=30))
        self.assertEqual(response.status_code, 200, response.text)
        punches = self.punches()
        self.assertEqual(len(punches), 2)
        self.assertEqual(set(punches.mapped('face_result')), {'skipped'})
        self.assertTrue(all(punches.mapped('face_review')))

    def test_offline_tap_queued_before_face_check_is_skipped(self):
        self.company.nfc_face_check_since = self.now_utc() - timedelta(minutes=10)
        tapped = self.now_utc() - timedelta(minutes=30)
        response = self.punch(self.token, photo=face_photo('colleague'), offline=True, tapped_at=tapped)
        self.assertEqual(response.status_code, 200, response.text)
        self.assertNotIn('face_review', response.json())
        self.assertRecordValues(self.punches(), [{'face_result': 'skipped', 'face_review': False}])

    def test_threshold_parameter(self):
        register_face(self.employee, 'lookalike')          # similarity 0.4 with the owner
        self.assertEqual(self.face_punch(self.token).status_code, 200)
        self.env['ir.config_parameter'].sudo().set_float('nfc_attendance.face_match_threshold', 0.5)
        self.attendances().check_in = self.now_utc() - timedelta(hours=1)
        self.assertError(self.face_punch(self.token), 422, 'face_mismatch')

    def test_exempt_and_switch_off_mean_no_face_check(self):
        self.company.nfc_min_gap_seconds = 0
        self.employee.nfc_face_exempt = True
        response = self.punch(self.token, photo=face_photo('colleague'))     # no face object: fine
        self.assertEqual(response.status_code, 200, response.text)
        self.employee.nfc_face_exempt = False
        self.company.nfc_face_check = False
        response = self.punch(self.token, photo=face_photo('colleague'))
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(self.punches().mapped('face_result'), ['none', 'none'])

    def test_engine_gone_saves_for_review(self):
        self.engine.ready = False
        with mute_logger('odoo.addons.nfc_attendance.models.nfc_api'):
            response = self.face_punch(self.token, person='colleague')
        self.assertEqual(response.status_code, 200, response.text)
        self.assertNotIn('face_review', response.json())
        self.assertRecordValues(self.punches(), [{'face_result': 'skipped', 'face_review': True}])

    def test_bad_face_object(self):
        for face in ('yes', ['blink'], {'blink': 'true'}):
            with self.subTest(face=face):
                self.assertError(self.punch(self.token, photo=face_photo('owner'), face=face), 400, 'bad_request')

    def test_refusal_body_is_stored_without_photo(self):
        self.assertError(self.face_punch(self.token, person='colleague'), 422, 'face_mismatch')
        body = json.loads(self.punches().response_body)
        self.assertEqual(set(body['error']), {'code', 'message', 'tries_left'})
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFacePunch` → most tests FAIL (every punch is accepted: no face check yet; `test_bad_face_object` gets 200 instead of 400).

- [ ] **Step 3: Implement** — in `nfc_attendance/models/nfc_api.py`, the import and the constants:

Replace:

```python
from .nfc_card import normalize_card_uid
```

with:

```python
from .. import face
from .nfc_card import normalize_card_uid
```

Replace:

```python
MAX_PHOTO_PIXELS = 20_000_000       # guard against decompression bombs
```

with:

```python
MAX_PHOTO_PIXELS = 20_000_000       # guard against decompression bombs
FACE_THRESHOLD_PARAM = 'nfc_attendance.face_match_threshold'
FACE_THRESHOLD_DEFAULT = 0.363      # OpenCV's cosine threshold for SFace
FACE_REFUSALS = 2                   # face_mismatch refusals within FACE_RETRY_WINDOW; the next try is saved
FACE_RETRY_WINDOW = timedelta(minutes=10)
```

The `face` object of the payload (`_nfc_parse_punch`; any `face` object means "the new app", `blink` is never a reason to refuse):

Replace:

```python
            faces = photo.get('faces')
            if faces is not None and (isinstance(faces, bool) or not isinstance(faces, int) or faces < 0):
                return "photo.faces must be a whole number"
        return {
            'photo': photo,
```

with:

```python
            faces = photo.get('faces')
            if faces is not None and (isinstance(faces, bool) or not isinstance(faces, int) or faces < 0):
                return "photo.faces must be a whole number"
        face_info = payload.get('face')
        if face_info is not None:
            if not isinstance(face_info, dict):
                return "face must be an object"
            if not isinstance(face_info.get('blink', False), bool):
                return "face.blink must be true or false"
        return {
            'photo': photo,
            'face': face_info,
```

Step 8b in `_nfc_punch`, after every action check and before recording (a `face_mismatch` refusal keeps the photo — it is already in `vals` — but not the `client_uuid`):

Replace:

```python
        if result == 'check_out' and self._nfc_single_check_in(employee):
            return self._nfc_reject(vals, *self._nfc_already_checked_in(attendance, tap))

        # 9. record
```

with:

```python
        if result == 'check_out' and self._nfc_single_check_in(employee):
            return self._nfc_reject(vals, *self._nfc_already_checked_in(attendance, tap))

        # 8b. face check: last, so a tap refused for another reason never counts as a failed try
        error = self._nfc_face_check(employee, tap, vals, now)
        if error:
            if error[1]['error']['code'] == 'face_mismatch':
                vals['client_uuid'] = False   # the app resends this tap with a new photo
            return self._nfc_reject(vals, *error)

        # 9. record
```

and the success body of a face that did not match but is saved (contract §1):

Replace:

```python
        body = {'result': result, 'time': iso_utc(event), 'site': place['label'], 'message': message}
        vals['result'] = result
```

with:

```python
        body = {'result': result, 'time': iso_utc(event), 'site': place['label'], 'message': message}
        if tap.get('face_failed'):
            body['face_review'] = True
            body['message'] = message + "\n" + self.env._("Your face didn't match: sent to HR for review.")
        vals['result'] = result
```

The two helpers, in the face check section (before `_nfc_location_error`):

Replace:

```python
    def _nfc_location_error(self, tap):
```

with:

```python
    def _nfc_face_threshold(self):
        return self.env['ir.config_parameter'].sudo().get_float(FACE_THRESHOLD_PARAM, FACE_THRESHOLD_DEFAULT)

    def _nfc_face_check(self, employee, tap, vals, now):
        """Face check spec §3.4, run just before the tap is recorded. Fills the face fields of
        ``vals``; returns an error (status, body) or None. A failed face that is still accepted
        (third try, or offline) sets ``tap['face_failed']`` and ``vals['face_review']``."""
        if not self._nfc_face_required(employee):
            return None
        since = employee.company_id.nfc_face_check_since
        if tap['offline'] and since and tap['tapped_at'] < since:
            vals['face_result'] = 'skipped'
            return None
        reference = employee.nfc_face_template
        if tap['offline'] and (tap['face'] is None or not reference):
            # D7: an offline tap is never refused for the face. Sent by an old app, or before the
            # employee registered: nothing to compare with, so HR checks the photo.
            vals.update(face_result='skipped', face_review=True)
            return None
        if tap['face'] is None:
            return self._nfc_error(422, 'update_app', self.env._("Update the TapIn360 app to check in."))
        if not reference:
            return self._nfc_error(
                409, 'face_registration_required', self.env._("Register your face to check in."))
        engine = face.get_engine()
        if not engine.available():
            # Switched on, then OpenCV went missing (server rebuilt): nobody is stuck at the door,
            # HR checks the photos instead.
            _logger.error("Face check is on but the face engine is not available: tap %s saved for Face review",
                          vals.get('client_uuid'))
            vals.update(face_result='skipped', face_review=True)
            return None
        photo = tap.get('photo_image')
        template = engine.best_face_template(bytes(photo)) if photo else None
        if template:
            vals['face_score'] = face.similarity(reference, template)
            if vals['face_score'] >= self._nfc_face_threshold():
                vals['face_result'] = 'match'
                return None
        vals['face_result'] = 'mismatch' if template else 'no_face'
        if not tap['offline']:
            refusals = self.env['nfc.attendance.punch'].search_count([
                ('employee_id', '=', employee.id),
                ('reject_code', '=', 'face_mismatch'),
                ('received_at', '>=', now - FACE_RETRY_WINDOW),
            ])
            if refusals < FACE_REFUSALS:
                message = (
                    self.env._("Your face doesn't match. Face the camera in good light and try again.")
                    if template else
                    self.env._("No face found in the photo. Face the camera and try again."))
                return self._nfc_error(422, 'face_mismatch', message, tries_left=FACE_REFUSALS - 1 - refusals)
        vals['face_review'] = True
        tap['face_failed'] = True
        return None

    def _nfc_location_error(self, tap):
```

Why this is safe under concurrency: `_nfc_serialize_employee` (before the parse) already makes two punches of one employee run one after the other, so the refusal count cannot be read twice by parallel tries.

- [ ] **Step 4: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance:TestFacePunch,/nfc_attendance:TestFaceSettingsApi,/nfc_attendance:TestPunch,/nfc_attendance:TestPhoto,/nfc_attendance:TestButtonCheckIn,/nfc_attendance:TestDeviceBinding` → `0 failed, 0 error(s)` except the two Arabic assertions of `TestFacePunch` (`test_old_app_must_update`, `test_no_face_found`: `Regex didn't match`), which pass after Task O10.

- [ ] **Checkpoint:** no commit.

### Task O8: Registration — `POST /nfc/api/v1/face/register`

**Files:**
- Modify: `nfc_attendance/controllers/main.py`, `nfc_attendance/models/nfc_api.py` (`_nfc_face_register`, `_nfc_face_photo_error`)
- Test: create `nfc_attendance/tests/test_face_register.py`; modify `nfc_attendance/tests/__init__.py`

- [ ] **Step 1: Write the failing test** — create `nfc_attendance/tests/test_face_register.py`:

```python
"""Face registration from the app (face check spec §3.6, API contract §1): POST /face/register."""
import base64

from odoo.tests import tagged
from odoo.tools import mute_logger

from odoo.addons.nfc_attendance.face import similarity

from .common import HARDWARE_ID, make_image
from .face_common import TEMPLATES, FaceCase, face_photo, register_face

ARABIC = r'[؀-ۿ]'


def b64(data):
    return base64.b64encode(data).decode()


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestFaceRegister(FaceCase):

    def setUp(self):
        super().setUp()
        self.token = self.get_token()

    def register(self, photos=None, lang='en', **overrides):
        payload = {
            'photos': photos if photos is not None else [b64(face_photo('owner')), b64(face_photo('owner'))],
            'consent': True,
            'app_version': '1.1.0',
            'device': {'hardware_id': HARDWARE_ID, 'local_ip': '192.168.1.25'},
        }
        payload.update(overrides)
        return self.api('POST', 'face/register', payload, token=self.token, lang=lang)

    def test_register(self):
        response = self.register()
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json(), {'registered': True, 'message': "Face registered."})
        employee = self.employee.sudo()
        self.assertAlmostEqual(similarity(employee.nfc_face_template, TEMPLATES['owner']), 1.0, places=5)
        self.assertEqual(len(bytes(employee.nfc_face_template)), 512)
        self.assertEqual(bytes(employee.nfc_face_photo), face_photo('owner'))
        self.assertTrue(employee.nfc_face_registered_at)
        self.assertEqual(employee.nfc_face_consent_at, employee.nfc_face_registered_at)
        self.assertEqual(employee.nfc_face_consent_app, '1.1.0')
        settings = self.api('GET', 'status', token=self.token).json()['settings']
        self.assertEqual(settings['face_check'], {'required': True, 'registered': True})
        self.assertNotIn('nfc_face_template', response.text + str(settings))

    def test_first_registration_counts(self):
        self.assertEqual(self.register().status_code, 200)
        error = self.assertError(self.register([b64(face_photo('colleague'))] * 2), 409, 'already_registered')
        self.assertEqual(error['message'], "Your face is already registered. Ask HR to reset it.")
        self.assertAlmostEqual(similarity(self.employee.sudo().nfc_face_template, TEMPLATES['owner']), 1.0, places=5)

    def test_face_check_off_or_exempt(self):
        self.employee.nfc_face_exempt = True
        error = self.assertError(self.register(), 409, 'face_check_off')
        self.assertEqual(error['message'], "Face check is not on for you.")
        self.employee.nfc_face_exempt = False
        self.company.nfc_face_check = False
        self.assertError(self.register(), 409, 'face_check_off')
        self.assertFalse(self.employee.sudo().nfc_face_template)

    def test_consent_required(self):
        for consent in (False, None, 'yes'):
            with self.subTest(consent=consent):
                self.assertError(self.register(consent=consent), 422, 'consent_required')
        error = self.assertError(self.register(consent=False, lang='ar'), 422, 'consent_required')
        self.assertRegex(error['message'], ARABIC)

    def test_photo_errors(self):
        owner, colleague = b64(face_photo('owner')), b64(face_photo('colleague'))
        cases = [
            ([owner, b64(face_photo())], 'no_face', "No face found. Look straight at the camera and try again."),
            ([b64(face_photo('owner', 'colleague')), owner], 'two_faces',
             "More than one face in the picture. Make sure you are alone and try again."),
            ([owner, colleague], 'face_photos_differ', "The two photos do not show the same face. Try again."),
            ([owner, '%%% not base64 %%%'], 'invalid_photo', None),
            ([owner, b64(make_image('GIF'))], 'invalid_photo', None),
        ]
        for photos, code, message in cases:
            with self.subTest(code=code):
                error = self.assertError(self.register(photos), 422, code)
                if message:
                    self.assertEqual(error['message'], message)
        for code in ('no_face', 'two_faces', 'face_photos_differ'):
            photos = {'no_face': [owner, b64(face_photo())], 'two_faces': [b64(face_photo('owner', 'colleague')), owner],
                      'face_photos_differ': [owner, colleague]}[code]
            with self.subTest(lang='ar', code=code):
                self.assertRegex(self.assertError(self.register(photos, lang='ar'), 422, code)['message'], ARABIC)
        self.assertFalse(self.employee.sudo().nfc_face_template)

    def test_bad_requests(self):
        for photos in ('one', [b64(face_photo('owner'))], [b64(face_photo('owner'))] * 3):
            with self.subTest(photos=photos):
                self.assertError(self.register(photos), 400, 'bad_request')
        self.assertError(self.api('POST', 'face/register', ['x'], token=self.token), 400, 'bad_request')

    def test_token_and_device(self):
        self.assertError(self.api('POST', 'face/register', {}, token='not-a-token'), 401, 'invalid_token')
        error = self.assertError(self.register(device={'hardware_id': 'another-phone'}), 403, 'device_not_allowed')
        self.assertTrue(error['message'])
        self.assertFalse(self.employee.sudo().nfc_face_template)

    def test_engine_missing_is_a_server_error(self):
        self.engine.ready = False
        with mute_logger('odoo.addons.nfc_attendance.models.nfc_api'):
            self.assertError(self.register(), 500, 'server_error')

    def test_registered_employee_can_check_in(self):
        self.assertEqual(self.register().status_code, 200)
        response = self.face_punch(self.token)
        self.assertEqual(response.json().get('result'), 'check_in', response.text)

    def test_reset_then_register_again(self):
        register_face(self.employee, 'colleague')
        self.employee.action_nfc_face_reset()
        self.assertEqual(self.register().status_code, 200)
        self.assertAlmostEqual(similarity(self.employee.sudo().nfc_face_template, TEMPLATES['owner']), 1.0, places=5)
```

Replace:

```python
from . import test_face_punch
```

with:

```python
from . import test_face_punch
from . import test_face_register
```

- [ ] **Step 2: Run, expect failures:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceRegister` → FAIL `404 != 200` (no route).

- [ ] **Step 3: Implement** — the route, in `nfc_attendance/controllers/main.py`:

Replace:

```python
    @http.route(PREFIX + 'logout', methods=['POST'], **ROUTE_OPTIONS)
```

with:

```python
    @http.route(PREFIX + 'face/register', methods=['POST'], **ROUTE_OPTIONS)
    def nfc_face_register(self, **_params):
        return self._nfc_dispatch(
            lambda api, token: api._nfc_face_register(token, self._nfc_json_body(), self._nfc_remote_ip()),
            authenticated=True)

    @http.route(PREFIX + 'logout', methods=['POST'], **ROUTE_OPTIONS)
```

and the business side, in the face check section of `nfc_attendance/models/nfc_api.py` (order: request shape → phone → Face check on → not registered yet → consent → photos → faces → same face):

Replace:

```python
    def _nfc_location_error(self, tap):
```

with:

```python
    def _nfc_face_register(self, token, payload, remote_ip=None):
        """POST /face/register (face check spec §3.6): two photos of one face -> the employee's
        template, the first photo, the consent. The first registration counts; HR resets it."""
        employee = token.employee_id
        self = self.with_company(employee.company_id)  # noqa: PLW0642
        if not isinstance(payload, dict):
            return self._nfc_bad_request("body must be a JSON object")
        device = payload.get('device')
        if device is None:
            device = {}
        if not isinstance(device, dict) or not isinstance(device.get('hardware_id', ''), (str, type(None))):
            return self._nfc_bad_request("device.hardware_id must be a string")
        if (employee.company_id.nfc_device_binding
                and (device.get('hardware_id') or '').strip() != token.nfc_device_id.hardware_id):
            return self._nfc_device_not_allowed()
        photos = payload.get('photos')
        if not isinstance(photos, list) or len(photos) != 2:
            return self._nfc_bad_request("photos must be a list of two photos")
        # Two registrations of one employee at once: the first one counts.
        self._nfc_serialize_employee(employee)
        if not self._nfc_face_required(employee):
            return self._nfc_error(409, 'face_check_off', self.env._("Face check is not on for you."))
        if employee.nfc_face_template:
            return self._nfc_error(
                409, 'already_registered', self.env._("Your face is already registered. Ask HR to reset it."))
        if payload.get('consent') is not True:
            return self._nfc_error(
                422, 'consent_required', self.env._("Agree to face check to register your face."))
        images = [decode_photo(photo) for photo in photos]
        if None in images:
            return self._nfc_invalid_photo()
        engine = face.get_engine()
        if not engine.available():
            _logger.error("Face registration of employee %s: the face engine is not available", employee.id)
            return self._nfc_server_error()
        try:
            templates = [engine.template(image) for image in images]
        except face.FaceError as error:
            return self._nfc_face_photo_error(error.code)
        if face.similarity(*templates) < self._nfc_face_threshold():
            return self._nfc_error(
                422, 'face_photos_differ', self.env._("The two photos do not show the same face. Try again."))
        now = fields.Datetime.now()
        employee.write({
            'nfc_face_template': BinaryBytes(face.mean_template(*templates)),
            'nfc_face_photo': BinaryBytes(images[0]),
            'nfc_face_registered_at': now,
            'nfc_face_consent_at': now,
            'nfc_face_consent_app': text(payload.get('app_version')),
        })
        return 200, {'registered': True, 'message': self.env._("Face registered.")}

    def _nfc_face_photo_error(self, code):
        if code == 'no_face':
            return self._nfc_error(
                422, 'no_face', self.env._("No face found. Look straight at the camera and try again."))
        if code == 'two_faces':
            return self._nfc_error(
                422, 'two_faces',
                self.env._("More than one face in the picture. Make sure you are alone and try again."))
        return self._nfc_invalid_photo()

    def _nfc_location_error(self, tap):
```

(The controller runs as superuser, so `employee.write` passes the "use Reset Face" guard of Task O3. Registration attempts write no tap row.)

- [ ] **Step 4: Run, expect success:** `-u nfc_attendance --test-tags /nfc_attendance:TestFaceRegister` → `0 failed, 0 error(s)` except the Arabic assertions of `test_consent_required` and the `lang='ar'` subtests of `test_photo_errors` (fixed in Task O10).

- [ ] **Step 5: Whole module:** `-u nfc_attendance --test-tags /nfc_attendance` → only the Arabic assertions above fail; then the same with `PYTHONPATH=$FACE_PKGS` → the same, and `TestOpenCvEngine` runs.

- [ ] **Checkpoint:** no commit.

### Task O9: tapin_tenant — who may switch, reset and exempt; seats; subscription

**Files:**
- Modify: `tapin_tenant/models/hr_employee.py`, `tapin_tenant/models/tapin_client_settings.py`, `tapin_tenant/models/nfc_api.py`, `tapin_tenant/views/tapin_client_settings_views.xml`, `tapin_tenant/views/hr_employee_views.xml`, `tapin_tenant/__manifest__.py`
- Test: create `tapin_tenant/tests/test_face_check.py`; modify `tapin_tenant/tests/__init__.py`

- [ ] **Step 1: Write the failing test** — create `tapin_tenant/tests/test_face_check.py`:

```python
"""Face check in a TapIn360 database (face check spec §3.1–3.2): only the client administrator and
TapIn360 support switch it, reset a face and exempt an employee; attendance officers review taps.
Vacating a seat deletes the face; the registration endpoint follows the subscription state."""
import base64
from datetime import datetime, timedelta

from odoo.exceptions import AccessError
from odoo.tests import TransactionCase, new_test_user, tagged

from odoo.addons.nfc_attendance.tests.common import HARDWARE_ID
from odoo.addons.nfc_attendance.tests.face_common import FaceCase, FakeEngineMixin, face_photo, register_face

from .common import TapinSubscriptionMixin, make_seat
from .test_lockdown import LockdownMixin

LOCKED = "Only your TapIn360 administrator"
NOTE = "Face check: employees register their face once in the app"


@tagged('post_install', '-at_install', 'tapin_tenant')
class TestFaceCheckRights(FakeEngineMixin, LockdownMixin, TransactionCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.subscription, cls.admin = cls.tapin_setup_client()
        cls.support = cls.env.ref('base.user_admin')
        cls.staff_admin = new_test_user(
            cls.env, 'tapin_face_staff',
            groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_manager')
        cls.officer = new_test_user(
            cls.env, 'tapin_face_officer', groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_user')
        cls.company = cls.env.ref('base.main_company')
        cls.employee = cls.env['hr.employee'].search(
            [('tapin_seat', '=', True)], order='tapin_seat_number desc', limit=1)

    def settings(self, user, **values):
        Settings = self.env(user=user)['tapin.client.settings']
        return Settings.create(dict(Settings.default_get(list(Settings._fields)), **values))

    def form_arch(self, user, model):
        return self.env(user=user)[model].get_views([(False, 'form')])['views']['form']['arch']

    def test_client_admin_and_support_switch_face_check(self):
        self.company.nfc_photo_required = False
        self.settings(self.admin, nfc_face_check=True)
        self.assertTrue(self.company.nfc_face_check)
        self.assertTrue(self.company.nfc_photo_required, "Face check switches photos on")
        self.settings(self.support, nfc_face_check=False)
        self.assertFalse(self.company.nfc_face_check)

    def test_staff_administrator_cannot_switch_face_check(self):
        with self.assertRaisesRegex(AccessError, "switch Face check"):
            self.settings(self.staff_admin, nfc_face_check=True)
        self.assertFalse(self.company.nfc_face_check)
        self.settings(self.staff_admin, nfc_punch_mode='manual')      # the other settings still work
        self.assertEqual(self.company.nfc_punch_mode, 'manual')
        self.assertIn(NOTE, self.form_arch(self.admin, 'tapin.client.settings'))
        self.assertNotIn(NOTE, self.form_arch(self.staff_admin, 'tapin.client.settings'))

    def test_reset_and_exempt(self):
        self.company.nfc_face_check = True
        register_face(self.employee)
        staff = self.employee.with_user(self.staff_admin)
        with self.assertRaisesRegex(AccessError, LOCKED):
            staff.action_nfc_face_reset()
        with self.assertRaisesRegex(AccessError, LOCKED):
            staff.nfc_face_exempt = True
        self.assertTrue(staff.fields_get(['nfc_face_exempt'], ['readonly'])['nfc_face_exempt']['readonly'])
        self.assertTrue(self.employee.sudo().nfc_face_template)

        admin = self.employee.with_user(self.admin)
        self.assertFalse(admin.fields_get(['nfc_face_exempt'], ['readonly'])['nfc_face_exempt']['readonly'])
        admin.nfc_face_exempt = True
        admin.nfc_face_exempt = False
        admin.action_nfc_face_reset()
        self.assertFalse(self.employee.sudo().nfc_face_template)
        register_face(self.employee)
        self.employee.with_user(self.support).action_nfc_face_reset()
        self.assertFalse(self.employee.sudo().nfc_face_template)

        self.assertIn('action_nfc_face_reset', self.form_arch(self.admin, 'hr.employee'))
        self.assertNotIn('action_nfc_face_reset', self.form_arch(self.staff_admin, 'hr.employee'))

    def test_officers_review_taps(self):
        punch = self.env['nfc.attendance.punch'].create({
            'employee_id': self.employee.id, 'company_id': self.company.id, 'result': 'check_in',
            'face_result': 'mismatch', 'face_review': True})
        punch.with_user(self.officer).action_face_mark_reviewed()
        self.assertRecordValues(punch, [{'face_review': False, 'face_reviewed_by': self.officer.id}])

    def test_vacating_a_seat_deletes_the_face(self):
        register_face(self.employee)
        self.employee.sudo().nfc_face_exempt = True
        self.employee.with_user(self.admin).action_tapin_vacate_seat()      # no history: reset in place
        employee = self.employee.sudo()
        self.assertFalse(employee.nfc_face_template or employee.nfc_face_photo or employee.nfc_face_registered_at)
        self.assertFalse(employee.nfc_face_exempt)

        employee.write({'name': 'Karim Adel'})
        register_face(employee)
        self.env['hr.attendance'].create({'employee_id': employee.id, 'check_in': datetime.now() - timedelta(hours=9),
                                          'check_out': datetime.now() - timedelta(hours=1)})
        self.employee.with_user(self.admin).action_tapin_vacate_seat()      # history: the person is archived
        self.assertFalse(employee.active)
        self.assertFalse(employee.nfc_face_template or employee.nfc_face_photo)


@tagged('post_install', '-at_install', 'tapin_tenant')
class TestFaceRegisterSubscription(TapinSubscriptionMixin, FaceCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.subscription = cls.tapin_configure()
        make_seat(cls.employee)

    def test_suspended_refuses_registration(self):
        token = self.get_token()
        self.tapin_state('suspended')
        photo = base64.b64encode(face_photo('owner')).decode()
        payload = {'photos': [photo, photo], 'consent': True, 'app_version': '1.1.0',
                   'device': {'hardware_id': HARDWARE_ID}}
        self.assertError(self.api('POST', 'face/register', payload, token=token), 403, 'subscription_inactive')
        self.assertFalse(self.employee.sudo().nfc_face_template)
        self.tapin_state('active')
        self.assertEqual(self.api('POST', 'face/register', payload, token=token).status_code, 200)
```

Replace:

```python
from . import test_gps_sites
```

with:

```python
from . import test_gps_sites
from . import test_face_check
```

- [ ] **Step 2: Run, expect failures:**

```bash
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance,tapin_tenant --test-enable \
  --test-tags /tapin_tenant:TestFaceCheckRights,/tapin_tenant:TestFaceRegisterSubscription --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/run.log | grep -E "(FAIL|ERROR):|tests when"
```

Expected: FAIL/ERROR in all six (`tapin.client.settings` has no `nfc_face_check`; the staff administrator may still reset; vacating keeps the face; a suspended registration answers 200).

- [ ] **Step 3: Rights and seats** — in `tapin_tenant/models/hr_employee.py`, a seat vacated in place forgets the face and the exemption:

Replace:

```python
                'emergency_contact', 'emergency_phone', 'category_ids', 'work_location_id', 'nfc_failed_pin_count',
                'nfc_locked_until')
```

with:

```python
                'emergency_contact', 'emergency_phone', 'category_ids', 'work_location_id', 'nfc_failed_pin_count',
                'nfc_locked_until', 'nfc_face_template', 'nfc_face_photo', 'nfc_face_registered_at',
                'nfc_face_consent_at', 'nfc_face_consent_app', 'nfc_face_exempt')
```

and the lock (same idea as `_tapin_sites_locked`: only in a database the master has set up, so `nfc_attendance`'s own tests keep its plain rule):

Replace:

```python
    def _tapin_seat_label(self):
```

with:

```python
    # ------------------------------------------------------------- face check

    def _tapin_face_locked(self):
        """True when the caller may not switch Face check, reset a face or exempt an employee: a
        database the master has set up, and not the client administrator, TapIn360 support (an Odoo
        administrator) or superuser mode. Staff users who are attendance administrators are locked."""
        return (not (self.env.su or self.env.user._is_system()
                     or self.env.user.has_group('tapin_tenant.group_tapin_client_admin'))
                and self.env['tapin.subscription']._tapin_get()._tapin_is_managed())

    def _nfc_face_admin(self):
        return not self._tapin_face_locked() and (super()._nfc_face_admin() or self.env.user._is_system())

    def _nfc_check_face_admin(self, message=None):
        if self._tapin_face_locked():
            raise AccessError(message or self.env._(
                "Only your TapIn360 administrator can reset a face or exempt an employee from face check."))
        return super()._nfc_check_face_admin(message)

    def _tapin_seat_label(self):
```

(`fields_get` of `nfc_attendance` calls `_nfc_face_admin`, so Exempt is read-only for the staff administrator without more code.)

- [ ] **Step 4: TapIn360 Settings** — in `tapin_tenant/models/tapin_client_settings.py`:

Replace:

```python
    'nfc_photo_required': 'nfc_photo_required',
```

with:

```python
    'nfc_photo_required': 'nfc_photo_required',
    'nfc_face_check': 'nfc_face_check',
```

Replace:

```python
    nfc_punch_mode = fields.Selection(
        [('auto', "Automatic"), ('manual', "Manual")], string="Punch Mode", required=True, default='auto',
```

with:

```python
    nfc_face_check = fields.Boolean(
        string="Face Check",
        help="Employees register their face once in the app; each check-in photo must match. Exempt "
             "employees on their Employees form. Needs the photo on every tap.")
    nfc_punch_mode = fields.Selection(
        [('auto', "Automatic"), ('manual', "Manual")], string="Punch Mode", required=True, default='auto',
```

Replace:

```python
    @api.model
    def default_get(self, fields_list):
```

with:

```python
    @api.onchange('nfc_face_check')
    def _onchange_nfc_face_check(self):
        if self.nfc_face_check:
            self.nfc_photo_required = True

    @api.model
    def default_get(self, fields_list):
```

Replace:

```python
        if values:
            company.write(values)
```

with:

```python
        if 'nfc_face_check' in values:
            self.env['hr.employee']._nfc_check_face_admin(
                self.env._("Only your TapIn360 administrator can switch Face check on or off."))
        if values:
            company.write(values)
```

(`_tapin_apply` writes all changed fields in one `company.write`, so switching Face check off and photos off in one save works; the engine check and the photo coupling of Task O2 apply.) In `tapin_tenant/views/tapin_client_settings_views.xml`:

Replace:

```xml
                            <field name="nfc_photo_required"/>
```

with:

```xml
                            <field name="nfc_photo_required" readonly="nfc_face_check"/>
                            <field name="nfc_face_check" groups="tapin_tenant.group_tapin_client_admin,base.group_system"/>
                            <div colspan="2" class="text-muted" groups="tapin_tenant.group_tapin_client_admin,base.group_system">
                                Face check: employees register their face once in the app; each check-in photo must
                                match. Exempt employees on their Employees form.
                            </div>
```

- [ ] **Step 5: Reset Face button, subscription, version** — in `tapin_tenant/views/hr_employee_views.xml` (an element `groups` attribute in an inherited view is allowed; the trap is only the view record's `group_ids`):

Replace:

```xml
            <xpath expr="//page[@name='nfc_app']/group" position="before">
```

with:

```xml
            <!-- Face check: only the client administrator and TapIn360 support reset a face. -->
            <xpath expr="//button[@name='action_nfc_face_reset']/.." position="attributes">
                <attribute name="groups">tapin_tenant.group_tapin_client_admin,base.group_system</attribute>
            </xpath>
            <xpath expr="//page[@name='nfc_app']/group" position="before">
```

In `tapin_tenant/models/nfc_api.py` (same answer as `/punch` while suspended):

Replace:

```python
    def _nfc_status(self, token):
```

with:

```python
    def _nfc_face_register(self, token, payload, remote_ip=None):
        if self.env['tapin.subscription']._tapin_get()._tapin_is_suspended():
            return self._tapin_subscription_inactive()
        return super()._nfc_face_register(token, payload, remote_ip)

    def _nfc_status(self, token):
```

In `tapin_tenant/__manifest__.py`:

Replace:

```python
    'version': '1.2',
```

with:

```python
    'version': '1.3',
```

- [ ] **Step 6: Run, expect success:** the Step 2 command → `0 failed, 0 error(s) of 6 tests`; then the whole `tapin_tenant` suite (`--test-tags /tapin_tenant`) → only the three known environment failures.

- [ ] **Checkpoint:** no commit.

### Task O10: Arabic and the `.pot` templates

**Files:**
- Modify: `nfc_attendance/i18n/nfc_attendance.pot` (fresh export), `nfc_attendance/i18n/ar.po`, `tapin_tenant/i18n/tapin_tenant.pot`, `tapin_tenant/i18n/ar.po`

- [ ] **Step 1: Fresh `nfc_attendance.pot`** — export it from a database with **only** `nfc_attendance` (with `tapin_tenant` installed the export also picks up `tapin_tenant`'s texts for the Sites action):

```bash
dropdb --if-exists tapin_c_nfc
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_nfc -i nfc_attendance --stop-after-init --http-port=8082 2>&1 | tail -1
$PY $ODOO/odoo-bin --addons-path=$ADDONS i18n export -d tapin_c_nfc -l pot -o $SCRATCH/nfc_attendance.pot nfc_attendance
cp $SCRATCH/nfc_attendance.pot $CLIENT/nfc_attendance/i18n/nfc_attendance.pot
```

Then list what `ar.po` lacks, with `$SCRATCH/po_diff.py` (run as `PYTHONPATH=$ODOO $PY $SCRATCH/po_diff.py POT PO`):

```python
"""msgids of a fresh .pot missing from a .po, and .po msgids the .pot no longer has."""
import sys

from odoo.tools.translate import PoFileReader

with open(sys.argv[1], 'rb') as file:
    pot = [row['src'] for row in PoFileReader(file)]
with open(sys.argv[2], 'rb') as file:
    po = {row['src'] for row in PoFileReader(file)}
missing = [src for src in pot if src not in po]
gone = sorted(po - set(pot))
print(f"missing {len(missing)}, gone {len(gone)}")
for src in missing:
    print('  +', repr(src))
for src in gone:
    print('  -', repr(src))
```

```bash
PYTHONPATH=$ODOO $PY $SCRATCH/po_diff.py $CLIENT/nfc_attendance/i18n/nfc_attendance.pot $CLIENT/nfc_attendance/i18n/ar.po | head -1
```

Expected: `missing 56, gone 0`.

- [ ] **Step 2: Arabic for `nfc_attendance`** (check-in «الحضور», check-out «الانصراف», tap «نقرة», face check «التحقق من الوجه», as in the app) — append these entries at the end of `nfc_attendance/i18n/ar.po`, after one blank line:

```po
#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/hr_employee.py:0
msgid "A face is registered in the TapIn360 app. Use Reset Face to delete it."
msgstr "يُسجَّل الوجه من تطبيق TapIn360. استخدم زر إعادة تعيين الوجه لحذفه."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Agree to face check to register your face."
msgstr "وافق على التحقق من الوجه لتسجيل وجهك."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__reject_code__update_app
msgid "App update needed"
msgstr "يلزم تحديث التطبيق"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_consent_app
msgid "Consent App Version"
msgstr "إصدار التطبيق عند الموافقة"

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_employee_view_form_nfc_attendance
msgid "Delete this face? The employee registers again at the next check-in."
msgstr "حذف هذا الوجه؟ سيسجّل الموظف وجهه من جديد عند تسجيل الحضور التالي."

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_res_company__nfc_face_check
#: model:ir.model.fields,help:nfc_attendance.field_res_config_settings__nfc_face_check
#: model_terms:ir.ui.view,arch_db:nfc_attendance.res_config_settings_view_form_nfc_attendance
msgid ""
"Employees register their face once in the app; each check-in photo must "
"match. Exempt employees on their Employees form."
msgstr "يسجّل الموظفون وجوههم مرة واحدة في التطبيق، ويجب أن تطابقها صورة كل تسجيل حضور. يمكن إعفاء موظف من نموذجه في الموظفين."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__hr_employee__nfc_face_status__exempt
msgid "Exempt"
msgstr "مُعفى"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_exempt
msgid "Exempt from Face Check"
msgstr "مُعفى من التحقق من الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_result
#: model:ir.model.fields,field_description:nfc_attendance.field_res_company__nfc_face_check
#: model:ir.model.fields,field_description:nfc_attendance.field_res_config_settings__nfc_face_check
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_employee_view_form_nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.nfc_attendance_punch_view_form
#: model_terms:ir.ui.view,arch_db:nfc_attendance.res_config_settings_view_form_nfc_attendance
msgid "Face Check"
msgstr "التحقق من الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_consent_at
msgid "Face Check Consent On"
msgstr "تاريخ الموافقة على التحقق من الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_res_company__nfc_face_check_since
msgid "Face Check Since"
msgstr "التحقق من الوجه مفعّل منذ"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_status
msgid "Face Check Status"
msgstr "حالة التحقق من الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_registered_at
msgid "Face Registered On"
msgstr "تاريخ تسجيل الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_review
msgid "Face Review"
msgstr "مراجعة الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_reviewed_by
msgid "Face Reviewed By"
msgstr "راجعها"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_reviewed_at
msgid "Face Reviewed On"
msgstr "تاريخ المراجعة"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_score
msgid "Face Score"
msgstr "درجة تطابق الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_template
msgid "Face Template"
msgstr "قالب الوجه"

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Face check is not on for you."
msgstr "التحقق من الوجه غير مفعّل لك."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/res_company.py:0
msgid "Face check is not ready on this server. Contact TapIn360 support."
msgstr "التحقق من الوجه غير جاهز على هذا الخادم. تواصل مع دعم TapIn360."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/res_company.py:0
msgid "Face check needs the photo on every tap. Switch Face check off first."
msgstr "يتطلب التحقق من الوجه صورة مع كل نقرة. أوقف التحقق من الوجه أولاً."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__reject_code__face_mismatch
msgid "Face mismatch"
msgstr "الوجه غير مطابق"

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__reject_code__face_registration_required
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_employee_view_search_nfc_attendance
msgid "Face not registered"
msgstr "الوجه غير مسجّل"

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Face registered."
msgstr "تم تسجيل الوجه."

#. module: nfc_attendance
#. odoo-javascript
#: code:addons/nfc_attendance/static/src/dashboard/attendance_dashboard.js:0
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_attendance_management_view_search_nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_attendance_view_search_nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.nfc_attendance_punch_view_search
msgid "Face review"
msgstr "مراجعة الوجه"

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.nfc_attendance_punch_view_form
msgid "Mark Reviewed"
msgstr "تمت المراجعة"

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__face_result__match
msgid "Match"
msgstr "مطابق"

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid ""
"More than one face in the picture. Make sure you are alone and try again."
msgstr "يوجد أكثر من وجه في الصورة. تأكد أنك وحدك وحاول مرة أخرى."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__face_result__none
msgid "No face check"
msgstr "بدون تحقق من الوجه"

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__face_result__no_face
msgid "No face found"
msgstr "لم يُعثر على وجه"

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "No face found in the photo. Face the camera and try again."
msgstr "لم يُعثر على وجه في الصورة. واجه الكاميرا وحاول مرة أخرى."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "No face found. Look straight at the camera and try again."
msgstr "لم يُعثر على وجه. انظر مباشرة إلى الكاميرا وحاول مرة أخرى."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__face_result__mismatch
msgid "No match"
msgstr "غير مطابق"

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__hr_employee__nfc_face_status__not_registered
msgid "Not registered"
msgstr "غير مسجّل"

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__hr_employee__nfc_face_status__off
msgid "Off"
msgstr "متوقف"

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/hr_employee.py:0
msgid ""
"Only attendance administrators can reset a face or exempt an employee from "
"face check."
msgstr "لا يمكن إعادة تعيين الوجه أو إعفاء موظف من التحقق من الوجه إلا لمديري الحضور."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_punch.py:0
msgid "Only attendance officers can review taps."
msgstr "لا يمكن مراجعة النقرات إلا لمسؤولي الحضور."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Register your face to check in."
msgstr "سجّل وجهك لتتمكن من تسجيل الحضور."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__hr_employee__nfc_face_status__registered
msgid "Registered"
msgstr "مسجّل"

#. module: nfc_attendance
#: model:ir.model.fields,field_description:nfc_attendance.field_hr_employee__nfc_face_photo
#: model:ir.model.fields,field_description:nfc_attendance.field_nfc_attendance_punch__face_reference
msgid "Registered Face"
msgstr "الوجه المسجّل"

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.nfc_attendance_punch_view_form
msgid "Registered face"
msgstr "الوجه المسجّل"

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_employee_view_form_nfc_attendance
msgid "Reset Face"
msgstr "إعادة تعيين الوجه"

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_nfc_attendance_punch__face_score
msgid ""
"Similarity of the tap photo with the registered face, -1 to 1 (a match from "
"0.363)."
msgstr "مدى تشابه صورة النقرة مع الوجه المسجّل، من -1 إلى 1 (مطابق ابتداءً من 0.363)."

#. module: nfc_attendance
#: model:ir.model.fields.selection,name:nfc_attendance.selection__nfc_attendance_punch__face_result__skipped
msgid "Skipped"
msgstr "تم التخطي"

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_nfc_attendance_punch__face_result
msgid "Skipped: queued on the phone before Face check was switched on."
msgstr "تم التخطي: حُفظت النقرة على الهاتف قبل تفعيل التحقق من الوجه."

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.nfc_attendance_punch_view_form
msgid "Tap photo"
msgstr "صورة النقرة"

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_nfc_attendance_punch__face_review
msgid "The face did not match, and the tap was saved for HR to check."
msgstr "لم يتطابق الوجه، وحُفظت النقرة لتراجعها الموارد البشرية."

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_hr_employee__nfc_face_photo
#: model:ir.model.fields,help:nfc_attendance.field_nfc_attendance_punch__face_reference
msgid "The first photo the employee registered in the app."
msgstr "أول صورة سجّلها الموظف في التطبيق."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "The two photos do not show the same face. Try again."
msgstr "الصورتان لا تُظهران الوجه نفسه. حاول مرة أخرى."

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_hr_employee__nfc_face_exempt
msgid ""
"This employee checks in without face check (for example a face covering or a"
" medical reason)."
msgstr "يسجّل هذا الموظف حضوره دون التحقق من الوجه (مثلاً بسبب غطاء للوجه أو لسبب طبي)."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Update the TapIn360 app to check in."
msgstr "حدّث تطبيق TapIn360 لتتمكن من تسجيل الحضور."

#. module: nfc_attendance
#: model:ir.model.fields,help:nfc_attendance.field_res_company__nfc_face_check_since
msgid ""
"When Face check was last switched on. A tap queued offline on a phone before"
" this time is accepted without a face check."
msgstr "آخر مرة فُعّل فيها التحقق من الوجه. تُقبل دون تحقق من الوجه النقرةُ المحفوظة على الهاتف دون اتصال قبل هذا الوقت."

#. module: nfc_attendance
#: model_terms:ir.ui.view,arch_db:nfc_attendance.hr_employee_view_form_nfc_attendance
msgid ""
"With Face check on (Settings), the employee registers their face once in the app and\n"
"                            every check-in photo must match it. Reset Face deletes it; the employee then registers\n"
"                            again. Archiving the employee deletes it too."
msgstr "عند تفعيل التحقق من الوجه (الإعدادات) يسجّل الموظف وجهه مرة واحدة في التطبيق، ويجب أن تطابقه صورة كل تسجيل حضور. زر إعادة تعيين الوجه يحذفه ثم يسجّل الموظف وجهه من جديد. أرشفة الموظف تحذفه أيضاً."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Your face didn't match: sent to HR for review."
msgstr "لم يتطابق وجهك: أُرسلت إلى الموارد البشرية للمراجعة."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Your face doesn't match. Face the camera in good light and try again."
msgstr "وجهك غير مطابق. واجه الكاميرا في إضاءة جيدة وحاول مرة أخرى."

#. module: nfc_attendance
#. odoo-python
#: code:addons/nfc_attendance/models/nfc_api.py:0
msgid "Your face is already registered. Ask HR to reset it."
msgstr "وجهك مسجّل مسبقاً. اطلب من الموارد البشرية إعادة تعيينه."
```

Re-run the Step 1 diff → `missing 0, gone 0`.

- [ ] **Step 3: `tapin_tenant`** — export and compare:

```bash
$PY $ODOO/odoo-bin --addons-path=$ADDONS i18n export -d tapin_c_client -l pot -o $SCRATCH/tapin_tenant.pot tapin_tenant
PYTHONPATH=$ODOO $PY $SCRATCH/po_diff.py $SCRATCH/tapin_tenant.pot $CLIENT/tapin_tenant/i18n/ar.po
```

Expected: `missing 5, gone 3`; the three "gone" ones ("No site yet", "Sites are set up by TapIn360: use Add locations …", "Once a site is here, …") are `tapin_tenant`'s translations of `nfc_attendance`'s Sites action help: keep them in `ar.po` and in `tapin_tenant.pot` (so do **not** replace `tapin_tenant.pot` with the export). Append these template entries at the end of `tapin_tenant/i18n/tapin_tenant.pot`, after one blank line:

```po
#. module: tapin_tenant
#: model:ir.model.fields,help:tapin_tenant.field_tapin_client_settings__nfc_face_check
msgid ""
"Employees register their face once in the app; each check-in photo must "
"match. Exempt employees on their Employees form. Needs the photo on every "
"tap."
msgstr ""

#. module: tapin_tenant
#: model:ir.model.fields,field_description:tapin_tenant.field_tapin_client_settings__nfc_face_check
msgid "Face Check"
msgstr ""

#. module: tapin_tenant
#: model_terms:ir.ui.view,arch_db:tapin_tenant.tapin_client_settings_view_form
msgid ""
"Face check: employees register their face once in the app; each check-in photo must\n"
"                                match. Exempt employees on their Employees form."
msgstr ""

#. module: tapin_tenant
#. odoo-python
#: code:addons/tapin_tenant/models/hr_employee.py:0
msgid ""
"Only your TapIn360 administrator can reset a face or exempt an employee from"
" face check."
msgstr ""

#. module: tapin_tenant
#. odoo-python
#: code:addons/tapin_tenant/models/tapin_client_settings.py:0
msgid "Only your TapIn360 administrator can switch Face check on or off."
msgstr ""
```

and these at the end of `tapin_tenant/i18n/ar.po`, after one blank line:

```po
#. module: tapin_tenant
#: model:ir.model.fields,help:tapin_tenant.field_tapin_client_settings__nfc_face_check
msgid ""
"Employees register their face once in the app; each check-in photo must "
"match. Exempt employees on their Employees form. Needs the photo on every "
"tap."
msgstr "يسجّل الموظفون وجوههم مرة واحدة في التطبيق، ويجب أن تطابقها صورة كل تسجيل حضور. يمكن إعفاء موظف من نموذجه في الموظفين. يتطلب صورة مع كل نقرة."

#. module: tapin_tenant
#: model:ir.model.fields,field_description:tapin_tenant.field_tapin_client_settings__nfc_face_check
msgid "Face Check"
msgstr "التحقق من الوجه"

#. module: tapin_tenant
#: model_terms:ir.ui.view,arch_db:tapin_tenant.tapin_client_settings_view_form
msgid ""
"Face check: employees register their face once in the app; each check-in photo must\n"
"                                match. Exempt employees on their Employees form."
msgstr "التحقق من الوجه: يسجّل الموظفون وجوههم مرة واحدة في التطبيق، ويجب أن تطابقها صورة كل تسجيل حضور. يمكن إعفاء موظف من نموذجه في الموظفين."

#. module: tapin_tenant
#. odoo-python
#: code:addons/tapin_tenant/models/hr_employee.py:0
msgid ""
"Only your TapIn360 administrator can reset a face or exempt an employee from"
" face check."
msgstr "لا يمكن إعادة تعيين الوجه أو إعفاء موظف من التحقق من الوجه إلا لمسؤول TapIn360 لديكم."

#. module: tapin_tenant
#. odoo-python
#: code:addons/tapin_tenant/models/tapin_client_settings.py:0
msgid "Only your TapIn360 administrator can switch Face check on or off."
msgstr "لا يمكن تفعيل التحقق من الوجه أو إيقافه إلا لمسؤول TapIn360 لديكم."
```

Re-run the diff → `missing 0, gone 3`.

- [ ] **Step 4: Run, expect success** (the upgrade loads the new Arabic terms):

```bash
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -u nfc_attendance,tapin_tenant --test-enable \
  --test-tags /nfc_attendance:TestArabicCatalog,/tapin_tenant:TestArabicCatalog,/nfc_attendance:TestFacePunch,/nfc_attendance:TestFaceRegister \
  --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/run.log | grep -E "(FAIL|ERROR):|tests when"
```

Expected: `0 failed, 0 error(s)` (every entry translated with its placeholders, and the Arabic answers of `/punch` and `/face/register`).

- [ ] **Checkpoint:** `grep -A1 'msgid "Your face' $CLIENT/nfc_attendance/i18n/ar.po` shows the Arabic of the face messages. No commit.

### Task O11: Full gates — fresh databases with and without OpenCV, fresh installs, upgrade from B

**Files:** none (checks only).

- [ ] **Step 1: Full suites on a fresh database, without OpenCV:**

```bash
dropdb --if-exists tapin_c_client
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client -i nfc_attendance,tapin_tenant --test-enable \
  --test-tags /nfc_attendance,/tapin_tenant --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/gate.log | grep -E "(FAIL|ERROR):|skipped|tests when"
```

Expected: `2 failed, 1 error(s) of 342 tests` (the baseline of Task O1 was 292) — exactly the three known environment failures (rtlcss ×2, safety net); skipped: `TestOpenCvEngine` ("opencv-python-headless and numpy are not installed"), `TestDashboardHoot`, `TestBannerBrowser`, `WebSuite`, `MobileWebSuite`.

- [ ] **Step 2: The same with OpenCV:**

```bash
dropdb --if-exists tapin_c_client_cv
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_client_cv -i nfc_attendance,tapin_tenant --test-enable \
  --test-tags /nfc_attendance,/tapin_tenant --stop-after-init --http-port=8081 2>&1 | tee $SCRATCH/gate_cv.log | grep -E "(FAIL|ERROR):|skipped|tests when"
```

Expected: `2 failed, 1 error(s) of 345 tests` (the three OpenCV tests ran), same three failures.

- [ ] **Step 3: Fresh installs without tests, with and without OpenCV:**

```bash
dropdb --if-exists tapin_c_fresh
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_fresh -i nfc_attendance,tapin_tenant --stop-after-init --http-port=8081 2>&1 | grep -E " (ERROR|CRITICAL) " ; echo "errors: $?"
$PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_fresh --no-http <<'EOF'
from odoo.exceptions import UserError
try:
    env.company.nfc_face_check = True
    print('CHECK switched on (unexpected)')
except UserError as error:
    print('CHECK refused:', error)
env.cr.rollback()
EOF
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_fresh --no-http <<'EOF'
env.company.nfc_face_check = True
print('CHECK on:', env.company.nfc_face_check, env.company.nfc_photo_required, bool(env.company.nfc_face_check_since))
env.cr.rollback()
EOF
```

Expected: `errors: 1` (grep found no ERROR line), then `CHECK refused: Face check is not ready on this server. Contact TapIn360 support.` (with a WARNING "the face engine is not available (No module named 'cv2')"), then `CHECK on: True True True`.

- [ ] **Step 4: Upgrade from the committed B state** (`feature/face-check` HEAD before this work, `cc1d928`; read-only export, no worktree):

```bash
rm -rf $SCRATCH/client-b && mkdir -p $SCRATCH/client-b
git -C $CLIENT archive HEAD | tar -x -C $SCRATCH/client-b
OLD=$ODOO/addons,$SCRATCH/client-b,/Users/macbook/workspace/tapin360/TapIn360-Master
dropdb --if-exists tapin_c_upgrade
$PY $ODOO/odoo-bin --addons-path=$OLD -d tapin_c_upgrade -i nfc_attendance,tapin_tenant --stop-after-init --http-port=8081 2>&1 | tail -1
$PY $ODOO/odoo-bin shell --addons-path=$OLD -d tapin_c_upgrade --no-http <<'EOF'
from datetime import datetime, timedelta
employee = env['hr.employee'].create({'name': 'Old Employee', 'barcode': '8001', 'pin': '1234'})
attendance = env['hr.attendance'].create({'employee_id': employee.id, 'in_mode': 'nfc', 'out_mode': 'nfc',
    'check_in': datetime.now() - timedelta(hours=3), 'check_out': datetime.now() - timedelta(hours=1)})
env['nfc.attendance.punch'].create({'employee_id': employee.id, 'company_id': env.company.id, 'result': 'check_in',
    'attendance_id': attendance.id, 'client_uuid': 'old-1'})
env.cr.commit()
EOF
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_upgrade -u nfc_attendance,tapin_tenant --stop-after-init --http-port=8081 2>&1 | grep -E " (ERROR|CRITICAL) "; echo "errors: $?"
$PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_upgrade --no-http <<'EOF'
punch = env['nfc.attendance.punch'].search([('client_uuid', '=', 'old-1')])
print('AFTER', punch.face_result, punch.face_review, punch.employee_id.nfc_face_status,
      env['ir.config_parameter'].get_float('nfc_attendance.face_match_threshold'),
      env['ir.module.module'].search([('name', 'in', ('nfc_attendance', 'tapin_tenant'))], order='name').mapped('latest_version'))
EOF
```

Expected: `errors: 1`, then `AFTER none False off 0.363 ['20.0.1.2', '20.0.1.3']` (old taps get `none`; no migration script needed).

- [ ] **Step 5:** `git -C $CLIENT status --short` → only the files of the file map. Leave the `tapin_c_*` databases for the owner (list them in the report: `tapin_c_client`, `tapin_c_client_cv`, `tapin_c_nfc`, `tapin_c_fresh`, `tapin_c_upgrade`). No commit.

### Task O12: Live HTTP smoke with the real engine (local)

**Files:** none (a script in `$SCRATCH`).

- [ ] **Step 1: Database and server** (nfc_attendance only, OpenCV on the path, port 8083, in the background):

```bash
dropdb --if-exists tapin_c_live
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_live -i nfc_attendance --stop-after-init --http-port=8083 2>&1 | tail -1
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_live --no-http <<'EOF'
env.company.write({'nfc_punch_mode': 'auto', 'nfc_min_gap_seconds': 0, 'nfc_face_check': True})
env['nfc.attendance.card'].create({'name': 'Head Office', 'card_uid': '04DB8FE23B1590',
                                   'latitude': 29.341204, 'longitude': 48.009902, 'radius_m': 100})
env['hr.employee'].create({'name': 'Smoke Owner', 'barcode': '9001', 'pin': '1234'})
env.cr.commit()
EOF
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_c_live --db-filter='^tapin_c_live$' \
  --http-port=8083 --http-interface=127.0.0.1 > $SCRATCH/live.log 2>&1 &
```

Wait until `$SCRATCH/live.log` shows `HTTP service running on 127.0.0.1:8083`.

- [ ] **Step 2: The script** `$SCRATCH/smoke.py` (run as `$PY $SCRATCH/smoke.py http://127.0.0.1:8083 $CLIENT/nfc_attendance/tests/face_photos`):

```python
"""Live smoke of Face check with the real engine. Usage: smoke.py BASE_URL PHOTO_DIR"""
import base64
import json
import sys
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

import requests

base, photos = sys.argv[1].rstrip('/') + '/nfc/api/v1/', Path(sys.argv[2])
KUWAIT = timezone(timedelta(hours=3))
DEVICE = {'id': 'smoke-1', 'hardware_id': 'smoke-hw-1', 'platform': 'android', 'model': 'Smoke', 'app_version': '1.1.0+1'}


def b64(name):
    return base64.b64encode((photos / name).read_bytes()).decode()


def call(method, path, body=None, token=None):
    headers = {'Accept-Language': 'en'}
    if token:
        headers['Authorization'] = f'Bearer {token}'
    response = requests.request(method, base + path, json=body, headers=headers, timeout=30)
    print(f"{method} {path} -> {response.status_code} {json.dumps(response.json(), ensure_ascii=False)}")
    return response


def punch(token, name, client_uuid=None):
    now = datetime.now(KUWAIT).isoformat(timespec='seconds')
    return call('POST', 'punch', {
        'client_uuid': client_uuid or str(uuid.uuid4()), 'card_uid': '04DB8FE23B1590', 'action': 'auto',
        'tapped_at': now, 'offline': False,
        'location': {'lat': 29.341204, 'lng': 48.009902, 'accuracy_m': 5, 'is_mocked': False},
        'device': {'hardware_id': DEVICE['hardware_id']},
        'photo': {'mime': 'image/jpeg', 'data': b64(name), 'taken_at': now, 'faces': 1},
        'face': {'blink': True}}, token)


def register(first, second):
    return call('POST', 'face/register', {'photos': [b64(first), b64(second)], 'consent': True,
                                          'app_version': '1.1.0', 'device': {'hardware_id': DEVICE['hardware_id']}}, token)


token = call('POST', 'login', {'login': '9001', 'password': '1234', 'device': DEVICE}).json()['token']
call('GET', 'status', token=token)
register('face_a1.jpg', 'face_b.jpg')            # two people -> face_photos_differ
register('face_a1.jpg', 'face_a2.jpg')            # registered
register('face_a1.jpg', 'face_a2.jpg')            # already_registered
call('GET', 'status', token=token)
punch(token, 'face_a2.jpg')                       # match -> check in
same = str(uuid.uuid4())
punch(token, 'face_b.jpg', same)                  # someone else: refused, tries_left 1
punch(token, 'face_b.jpg', same)                  # refused, tries_left 0
punch(token, 'face_b.jpg', same)                  # third: saved for HR review
punch(token, 'face_b.jpg', same)                  # replay of the saved tap
```

- [ ] **Step 3: Run it.** Expected (times and token differ):

```text
POST login -> 200 {... "settings": {"punch_mode": "auto", "photo_required": true, "face_check": {"required": true, "registered": false}, "checkin_method": "card", "sites": []}, ...}
GET status -> 200 {... "face_check": {"required": true, "registered": false} ...}
POST face/register -> 422 {"error": {"code": "face_photos_differ", "message": "The two photos do not show the same face. Try again."}}
POST face/register -> 200 {"registered": true, "message": "Face registered."}
POST face/register -> 409 {"error": {"code": "already_registered", "message": "Your face is already registered. Ask HR to reset it."}}
GET status -> 200 {... "face_check": {"required": true, "registered": true} ...}
POST punch -> 200 {"result": "check_in", ..., "message": "Checked in at 17:52 — Head Office"}
POST punch -> 422 {"error": {"code": "face_mismatch", "message": "Your face doesn't match. Face the camera in good light and try again.", "tries_left": 1}}
POST punch -> 422 {"error": {"code": "face_mismatch", "message": "Your face doesn't match. Face the camera in good light and try again.", "tries_left": 0}}
POST punch -> 200 {"result": "check_out", ..., "message": "Checked out at 17:52 — Head Office\nYour face didn't match: sent to HR for review.", "face_review": true}
POST punch -> 200 {... the same body ...}
```

Then the stored taps:

```bash
PYTHONPATH=$FACE_PKGS $PY $ODOO/odoo-bin shell --addons-path=$ADDONS -d tapin_c_live --no-http <<'EOF'
for punch in env['nfc.attendance.punch'].search([], order='id'):
    print('ROW', punch.result, punch.reject_code, punch.face_result, round(punch.face_score, 3), punch.face_review, bool(punch.client_uuid))
EOF
```

Expected (scores ±0.02 on other CPUs):

```text
ROW check_in False match 0.924 False True
ROW rejected face_mismatch mismatch 0.114 False False
ROW rejected face_mismatch mismatch 0.114 False False
ROW check_out False mismatch 0.114 True True
```

- [ ] **Step 4:** stop the server (`kill %1`, or the PID from `lsof -iTCP:8083 -sTCP:LISTEN`); keep `tapin_c_live` for the owner's browser check of the tap form (both photos side by side, score, Mark Reviewed) and the dashboard tile.

- [ ] **Checkpoint (Part O done):** report to the orchestrator: `git -C $CLIENT status --short`, the gate counts of Task O11 (342 / 345 tests, the three known failures), the smoke output, the databases left. No commit, no push, no deploy.

---

## Part A — App (TapIn360-App-face)

### Commands

```bash
cd /Users/macbook/workspace/tapin360/TapIn360-App-face
flutter pub get
flutter test test/core/face/face_liveness_test.dart   # one file
flutter analyze lib test                               # must say "No issues found!"
flutter test                                           # full suite, one run at a time (the machine is loaded)
```

**Baseline (2026-11-29, before Task A1):** `flutter test` → `+420: All tests passed!`; `flutter analyze lib test` → `No issues found!`. This plan adds 111 tests → **531**.

**Checked while planning:** every code block of this Part was applied, task by task, to a throw-away copy of this worktree in the scratchpad (not to the worktree). After each group of tasks, the analyzer and the tests of that group were run. At the end: `flutter analyze lib test` → `No issues found!` and `flutter test` → `+531: All tests passed!`. Nothing was changed in `TapIn360-App-face` except this plan file.

### Decisions made while planning (flag to the owner, do not silently change)

1. **Where registration hooks in:** the router. A pure `redirectFor(session, location)` sends a logged-in session whose `needsFaceRegistration` is true to `/face`, from every page. That covers "after login", "after any `/status` refresh" and "a punch answered `face_registration_required`" with one rule. Home (NFC, GPS, taps) cannot be reached until a face is registered. `/face` stays open after success, so "Face registered" can be shown; **Continue** goes Home.
2. **Not now** logs out without the "discard N taps" question and **keeps** waiting taps: they belong to this employee and are sent after their next login (another employee's login closes them, as today). Login then shows "Ask HR about face check." (in memory, not kept across restarts).
3. **Liveness thresholds** (`face_liveness.dart`): eyes count as open at a mean eye-open probability ≥ 0.6 and as closed at ≤ 0.3 (the gap ignores squints; using the mean of both eyes means a wink is not a blink); a blink is open → closed → open. A head turn is |yaw| ≥ 25°, above the photo rule's 20° "facing the camera" limit. A face is lost after 2 frames in a row with no face or with two faces, which restarts the current step. Photo 1 is taken after 2 good frames in a row.
4. **Head-turn direction is not trusted.** ML Kit's yaw sign depends on whether the camera mirrors its frames (the Android front camera does not; the iPhone front camera does). So the first turn may go either way and the second must go the other way. Anyone who follows "left, then right" passes on both platforms.
5. **Check-in blink fallback:** while waiting for the blink, the shutter is locked. After 10 s without a blink (glasses, glare), it unlocks and takes the photo with `blink: false`. The server matches the face either way, so nobody is stuck at the door (D1). A camera without live frames counts down as today (`blink: false`).
6. ML Kit **classification (eye probabilities) is switched on only when face check is on** (`MlKitFaceFinder(eyes: true)`). The detector is unchanged for everyone else.
7. **`tries_left` wording:** 1 → server message only; 0 → plus "If it doesn't match again, it will be saved and sent to HR for review.". The `face_mismatch` result screen does not close by itself; it stays until **Try again** or **Done**.
8. **Queue database v4:** two columns (`tries_left`, `face_review`). Every **waiting** punch stored by the app before face check gets `"face": {"blink": false}` added. Without it, a server with face check on would refuse that punch as `update_app` (an old app) and the tap would be lost. With it, the server matches its photo like any other offline tap (D7).
9. Registration sends `app_version` as login does (`1.1.0+<build>`, from `describeDevice`). The contract example shows `"1.1.0"`; the server only stores the text.
10. **Try again after a registration refusal:** a photo problem (`no_face`, `two_faces`, `face_photos_differ`, `invalid_photo`, `consent_required`, any other) → a new guide. No answer, `device_not_allowed` or `access_switched_off` → the same photos again. `already_registered` or `face_check_off` → `/status` is read again, and the flow ends if no registration is needed any more. A 401 ends the session, as for punches.
11. A successful registration is stored at once, so a restart does not ask again.
12. A phone whose camera streams no live frames cannot register. It shows "This phone's camera can't run the face check. Ask HR about face check.".
13. **Try again on `face_mismatch`** reuses the stored tap row. Its status goes back to Waiting with the new photo and a new `face` object. Its `client_uuid`, `tapped_at`, location and device stay the same. History shows one row.

---

### Task A1: Texts (EN / AR)

**Files:** Modify `assets/translations/en.json`, `assets/translations/ar.json`. Test: `test/core/l10n_keys_test.dart`.

- [ ] **Step 1: Failing test.** Add to `main()` of `test/core/l10n_keys_test.dart`, after the last test:

```dart
  test('face check texts (face check §4.3) exist in English and Arabic', () {
    const keys = {
      'face.consent_title',
      'face.consent_body',
      'face.agree',
      'face.not_now',
      'face.ask_hr',
      'face.title',
      'face.step',
      'face.look_straight',
      'face.blink',
      'face.turn_left',
      'face.turn_right',
      'face.no_live_camera',
      'face.sending',
      'face.registered',
      'face.registered_body',
      'face.continue',
      'face.failed',
      'face.blink_hint',
      'face.last_try',
      'result.row_face_review',
      'result.reason.face_mismatch',
    };
    expect(_keys(load('en')), containsAll(keys));
    expect(_keys(load('ar')), containsAll(keys));
  });
```

- [ ] **Step 2: Run** `flutter test test/core/l10n_keys_test.dart` → FAIL (`face check texts …`: missing keys).

- [ ] **Step 3: English.** In `assets/translations/en.json`:
  - in `result`, replace `"row_location_photo": "Location and photo recorded",` with
    ```json
    "row_location_photo": "Location and photo recorded",
    "row_face_review": "Photo sent to HR for review",
    ```
  - in `result.reason`, replace `"no_sites": "No sites set up"` with
    ```json
      "no_sites": "No sites set up",
      "face_mismatch": "Face doesn't match"
    ```
  - after the closing `},` of the `photo` object (the line after `"camera_failed": "The camera could not start."`), before `"history": {`, insert:
    ```json
      "face": {
        "consent_title": "Face check",
        "consent_body": "Your company uses face check. TapIn360 stores a face template on your company's TapIn360 server, only for attendance. HR can delete it; it is deleted when you leave.",
        "agree": "Agree",
        "not_now": "Not now",
        "ask_hr": "Ask HR about face check.",
        "title": "Register your face",
        "step": "Step {n} of {total}",
        "look_straight": "Look straight",
        "blink": "Blink",
        "turn_left": "Turn your head left",
        "turn_right": "Turn your head right",
        "no_live_camera": "This phone's camera can't run the face check. Ask HR about face check.",
        "sending": "Registering your face…",
        "registered": "Face registered",
        "registered_body": "You can now check in.",
        "continue": "Continue",
        "failed": "Face registration failed ({code}).",
        "blink_hint": "Blink to take the photo",
        "last_try": "If it doesn't match again, it will be saved and sent to HR for review."
      },
    ```

- [ ] **Step 4: Arabic.** In `assets/translations/ar.json`, at the same three places:
  - `"row_location_photo": "تم تسجيل الموقع والصورة",` →
    ```json
    "row_location_photo": "تم تسجيل الموقع والصورة",
    "row_face_review": "أُرسلت الصورة إلى الموارد البشرية للمراجعة",
    ```
  - `"no_sites": "لا توجد مواقع معدّة"` →
    ```json
      "no_sites": "لا توجد مواقع معدّة",
      "face_mismatch": "الوجه غير مطابق"
    ```
  - after the `photo` object, before `"history": {`:
    ```json
      "face": {
        "consent_title": "التحقق من الوجه",
        "consent_body": "تستخدم شركتك التحقق من الوجه. يحفظ TapIn360 نموذجًا لوجهك على خادم TapIn360 الخاص بشركتك، لتسجيل الحضور فقط. يمكن لقسم الموارد البشرية حذفه، ويُحذف عند تركك العمل.",
        "agree": "موافق",
        "not_now": "ليس الآن",
        "ask_hr": "اسأل قسم الموارد البشرية عن التحقق من الوجه.",
        "title": "سجّل وجهك",
        "step": "الخطوة {n} من {total}",
        "look_straight": "انظر إلى الكاميرا مباشرة",
        "blink": "ارمش بعينيك",
        "turn_left": "أدر رأسك إلى اليسار",
        "turn_right": "أدر رأسك إلى اليمين",
        "no_live_camera": "لا تستطيع كاميرا هذا الهاتف إجراء التحقق من الوجه. اسأل قسم الموارد البشرية عن التحقق من الوجه.",
        "sending": "جارٍ تسجيل وجهك…",
        "registered": "تم تسجيل الوجه",
        "registered_body": "يمكنك الآن تسجيل الحضور.",
        "continue": "متابعة",
        "failed": "تعذّر تسجيل الوجه ({code}).",
        "blink_hint": "ارمش لالتقاط الصورة",
        "last_try": "إذا لم يتطابق الوجه مرة أخرى، فسيُحفظ التسجيل ويُرسل إلى الموارد البشرية للمراجعة."
      },
    ```

- [ ] **Step 5: Run** `flutter test test/core/l10n_keys_test.dart` → PASS (3 tests: same keys, used keys exist, face texts).

**Checkpoint:** `python3 -m json.tool assets/translations/en.json > /dev/null && python3 -m json.tool assets/translations/ar.json > /dev/null` → no output (both valid JSON).

---

### Task A2: Face check settings, new error codes, face review on a 200

**Files:** Modify `lib/core/api/api_models.dart`, `lib/core/api/error_codes.dart`. Test: `test/core/api/api_models_test.dart`.

- [ ] **Step 1: Failing test.** In `test/core/api/api_models_test.dart` add the import `import 'package:nfc_attendance/core/api/error_codes.dart';` and, at the end of `main()` (it already has the `login(Object? settings)` helper), add:

```dart
  group('face check (face check §3.7)', () {
    test('login: settings.face_check is read', () {
      final result = LoginResult.fromJson(login({
        'punch_mode': 'auto',
        'photo_required': true,
        'face_check': {'required': true, 'registered': false},
      }))!;
      expect(result.faceCheck, const FaceCheck(isRequired: true));
      expect(result.faceCheck.needsRegistration, isTrue);
    });

    test('a server without face check (or a garbled value): off', () {
      final result = LoginResult.fromJson(login({'punch_mode': 'auto', 'photo_required': true}))!;
      expect(result.faceCheck, FaceCheck.off);
      expect(result.faceCheck.needsRegistration, isFalse);
      expect(LoginResult.fromJson(login({'face_check': 'yes'}))!.faceCheck, FaceCheck.off);
      expect(LoginResult.fromJson(login(null))!.faceCheck, FaceCheck.off);
    });

    test('status: same parsing; registered → no registration needed', () {
      final status = StatusResult.fromJson({
        'employee': {'id': 17, 'name': 'Ahmed Ali'},
        'state': 'checked_out',
        'settings': {
          'photo_required': true,
          'face_check': {'required': true, 'registered': true},
        },
      })!;
      expect(status.faceCheck, const FaceCheck(isRequired: true, isRegistered: true));
      expect(status.faceCheck.needsRegistration, isFalse);
    });

    test('FaceCheck JSON round trip', () {
      const check = FaceCheck(isRequired: true);
      expect(check.toJson(), {'required': true, 'registered': false});
      expect(FaceCheck.fromJson(check.toJson()), check);
    });

    test('punch 200: face_review is read; absent → false', () {
      final review = PunchResult.fromJson({'result': 'check_in', 'message': 'x', 'face_review': true});
      expect(review.faceReview, isTrue);
      expect(PunchResult.fromJson({'result': 'check_in', 'message': 'x'}).faceReview, isFalse);
    });

    test('the new punch codes are known', () {
      expect(ErrorCodes.all, containsAll(['update_app', 'face_registration_required', 'face_mismatch']));
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/core/api/api_models_test.dart` → FAIL (compile errors: `FaceCheck`, `faceCheck`, `faceReview` are not defined).

- [ ] **Step 3: Implement `api_models.dart`.** After the `Site` class (before `class Employee`), add:

```dart
/// `settings.face_check` of `/login` and `/status` (face check §3.7). [isRequired]: the company
/// switch is on and the employee is not exempt; [isRegistered]: the employee's face is registered.
/// Absent (a server without face check) → [off].
class FaceCheck {
  const FaceCheck({this.isRequired = false, this.isRegistered = false});

  static const off = FaceCheck();

  final bool isRequired;
  final bool isRegistered;

  /// The registration flow comes before anything else (face check §4.1).
  bool get needsRegistration => isRequired && !isRegistered;

  static FaceCheck fromJson(Object? json) => json is Map
      ? FaceCheck(isRequired: json['required'] == true, isRegistered: json['registered'] == true)
      : off;

  Map<String, Object?> toJson() => {'required': isRequired, 'registered': isRegistered};

  @override
  bool operator ==(Object other) =>
      other is FaceCheck && other.isRequired == isRequired && other.isRegistered == isRegistered;

  @override
  int get hashCode => Object.hash(isRequired, isRegistered);
}
```

Replace the whole `LoginResult` class with:

```dart
class LoginResult {
  const LoginResult({
    required this.token,
    required this.employee,
    required this.punchMode,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.serverTime,
  });

  final String token;
  final Employee employee;
  final PunchMode punchMode;

  /// `settings.photo_required` (spec §15.1); absent → false.
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §4.1); absent → card, none.
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7); absent → off.
  final FaceCheck faceCheck;
  final DateTime? serverTime;

  static LoginResult? fromJson(Map<String, Object?> json) {
    final token = json['token'];
    final employee = Employee.fromJson(json['employee']);
    if (token is! String || token.isEmpty || employee == null) return null;
    final settings = json['settings'];
    return LoginResult(
      token: token,
      employee: employee,
      punchMode: PunchMode.parse(settings is Map ? settings['punch_mode'] : null),
      photoRequired: settings is Map && settings['photo_required'] == true,
      checkinMethod: CheckinMethod.parse(settings is Map ? settings['checkin_method'] : null),
      sites: Site.listFromJson(settings is Map ? settings['sites'] : null),
      faceCheck: FaceCheck.fromJson(settings is Map ? settings['face_check'] : null),
      serverTime: parseServerTime(json['server_time']),
    );
  }
}
```

Replace the whole `PunchResult` class with:

```dart
class PunchResult {
  const PunchResult({required this.result, required this.message, this.time, this.site, this.faceReview = false});

  /// `check_in` or `check_out`.
  final String result;
  final String message;
  final DateTime? time;
  final String? site;

  /// `face_review`: recorded, but the face did not match; saved for HR review (face check §3.4).
  final bool faceReview;

  /// Any 200 means the server recorded the tap, so parsing is lenient.
  static PunchResult fromJson(Map<String, Object?> json) {
    final result = json['result'];
    final message = json['message'];
    final site = json['site'];
    return PunchResult(
      result: result is String ? result : '',
      message: message is String ? message : '',
      time: parseServerTime(json['time']),
      site: site is String ? site : null,
      faceReview: json['face_review'] == true,
    );
  }

  Map<String, Object?> toJson() => {
    'result': result,
    'message': message,
    'time': time?.toIso8601String(),
    'site': site,
    if (faceReview) 'face_review': true,
  };
}
```

Replace the whole `StatusResult` class with:

```dart
class StatusResult {
  const StatusResult({
    required this.employee,
    required this.state,
    required this.punchMode,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.since,
    this.site,
    this.serverTime,
  });

  final Employee employee;
  final AttendanceState state;
  final PunchMode punchMode;

  /// `settings.photo_required` (§15.1; top-level `photo_required` also read).
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §4.1); absent → card, none.
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7); absent → off.
  final FaceCheck faceCheck;
  final DateTime? since;
  final String? site;
  final DateTime? serverTime;

  static StatusResult? fromJson(Map<String, Object?> json) {
    final employee = Employee.fromJson(json['employee']);
    final state = switch (json['state']) {
      'checked_in' => AttendanceState.checkedIn,
      'checked_out' => AttendanceState.checkedOut,
      _ => null,
    };
    if (employee == null || state == null) return null;
    final site = json['site'];
    final settings = json['settings'];
    return StatusResult(
      employee: employee,
      state: state,
      punchMode: PunchMode.parse(json['punch_mode']),
      photoRequired:
          (settings is Map && settings['photo_required'] == true) || json['photo_required'] == true,
      checkinMethod: CheckinMethod.parse(settings is Map ? settings['checkin_method'] : null),
      sites: Site.listFromJson(settings is Map ? settings['sites'] : null),
      faceCheck: FaceCheck.fromJson(settings is Map ? settings['face_check'] : null),
      since: parseServerTime(json['since']),
      site: site is String ? site : null,
      serverTime: parseServerTime(json['server_time']),
    );
  }
}
```

- [ ] **Step 4: Implement `error_codes.dart`.** After `static const noSites = 'no_sites';` add:

```dart

  /// Face check applies and the punch has no `face` object: an app without face check
  /// (face check §3.4). Final.
  static const updateApp = 'update_app';

  /// Face check applies and the employee has no face registered yet: the app opens the
  /// registration flow (face check §4.2). Final for this tap.
  static const faceRegistrationRequired = 'face_registration_required';

  /// Online, the face did not match (or none was found); `tries_left` in the error. The server did
  /// not keep the `client_uuid`, so the same tap may be sent again with a new photo.
  static const faceMismatch = 'face_mismatch';

  // `POST /face/register` refusals (face check §3.6).
  static const alreadyRegistered = 'already_registered';
  static const faceCheckOff = 'face_check_off';
  static const consentRequired = 'consent_required';
  static const noFace = 'no_face';
  static const twoFaces = 'two_faces';
  static const facePhotosDiffer = 'face_photos_differ';
```

and in `all`, after `noSites,` add:

```dart
    updateApp,
    faceRegistrationRequired,
    faceMismatch,
    alreadyRegistered,
    faceCheckOff,
    consentRequired,
    noFace,
    twoFaces,
    facePhotosDiffer,
```

- [ ] **Step 5: Run** `flutter test test/core/api/api_models_test.dart` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`; `flutter test test/core/api` → all pass.

---

### Task A3: `POST /face/register` in the API client

**Files:** Modify `lib/core/api/attendance_api.dart`. Test: `test/core/api/attendance_api_test.dart`.

- [ ] **Step 1: Failing test.** In `test/core/api/attendance_api_test.dart` add the imports `import 'dart:convert';` and `import 'dart:typed_data';`, and at the end of `main()`:

```dart
  group('face/register (face check §3.6)', () {
    final photos = [
      Uint8List.fromList([0xFF, 0xD8, 1, 0xFF, 0xD9]),
      Uint8List.fromList([0xFF, 0xD8, 2, 0xFF, 0xD9]),
    ];

    Future<ApiOutcome<bool>> register() => api.registerFace(
      photos: photos,
      appVersion: '1.1.0+5',
      hardwareId: 'a1b2c3d4e5f60718',
      localIp: '192.168.1.25',
    );

    test('POSTs both photos (base64) with consent, app version and device, with the Bearer token', () async {
      adapter.handler = (_) => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
      final outcome = await register();
      expect((outcome as ApiOk<bool>).value, isTrue);
      final request = adapter.requests.single;
      expect(request.method, 'POST');
      expect(request.uri.toString(), '$base/face/register');
      expect(request.headers['Authorization'], 'Bearer tok-1');
      expect(adapter.bodyOf(0), {
        'photos': [base64Encode(photos[0]), base64Encode(photos[1])],
        'consent': true,
        'app_version': '1.1.0+5',
        'device': {'hardware_id': 'a1b2c3d4e5f60718', 'local_ip': '192.168.1.25'},
      });
    });

    const refusals = <(int, String)>[
      (409, 'already_registered'),
      (409, 'face_check_off'),
      (422, 'consent_required'),
      (422, 'invalid_photo'),
      (422, 'no_face'),
      (422, 'two_faces'),
      (422, 'face_photos_differ'),
      (403, 'device_not_allowed'),
    ];
    for (final (status, code) in refusals) {
      test('$status $code → rejected with the server message', () async {
        adapter.handler = (_) => jsonResponse(status, errorBody(code, 'msg $code'));
        final rejected = await register() as ApiRejected<bool>;
        expect((rejected.status, rejected.code, rejected.message), (status, code, 'msg $code'));
      });
    }

    test('200 without "registered": true is not taken as registered', () async {
      adapter.handler = (_) => jsonResponse(200, {'ok': true});
      expect(await register(), isA<ApiUnreachable<bool>>());
    });

    test('connection error → unreachable', () async {
      adapter.handler = (request) =>
          throw DioException.connectionError(requestOptions: request, reason: 'Connection refused');
      expect(await register(), isA<ApiUnreachable<bool>>());
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/core/api/attendance_api_test.dart` → FAIL (`registerFace` isn't defined).

- [ ] **Step 3: Implement.** In `lib/core/api/attendance_api.dart` add `import 'dart:typed_data';` after `import 'dart:convert';`, and after the `punch` method:

```dart
  /// `POST /face/register` (face check §3.6): the two straight photos of the guided registration
  /// (base64 JPEG, as punch photos), the consent, the app version and the `device` block of
  /// `/punch`. `200 {"registered": true}` → true.
  Future<ApiOutcome<bool>> registerFace({
    required List<Uint8List> photos,
    required String appVersion,
    required String hardwareId,
    required String? localIp,
  }) async {
    final raw = await _send(
      'POST',
      'face/register',
      body: {
        'photos': [for (final photo in photos) base64Encode(photo)],
        'consent': true,
        'app_version': appVersion,
        'device': {'hardware_id': hardwareId, 'local_ip': localIp},
      },
    );
    return _typed<bool>(raw, (json) => json['registered'] == true ? true : null);
  }
```

- [ ] **Step 4: Run** `flutter test test/core/api/attendance_api_test.dart` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A4: Session and its storage carry face check

**Files:** Modify `lib/core/session/session.dart`, `lib/core/storage/session_store.dart`. Tests: create `test/core/session/session_test.dart`; modify `test/core/storage/session_store_test.dart`.

- [ ] **Step 1: Failing tests.** Create `test/core/session/session_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/session/session.dart';

void main() {
  const url = 'https://acme.tapin360.co/nfc/api/v1';
  const employee = Employee(id: 17, name: 'Ahmed Ali');
  const loggedIn = Session(deviceId: 'dev-1', serverUrl: url, token: 'tok', employee: employee);
  const needsFace = Session(
    deviceId: 'dev-1',
    serverUrl: url,
    token: 'tok',
    employee: employee,
    photoRequired: true,
    faceCheck: FaceCheck(isRequired: true),
  );

  test('needs registration: logged in, face check on, no face', () {
    expect(needsFace.needsFaceRegistration, isTrue);
    expect(loggedIn.needsFaceRegistration, isFalse, reason: 'face check off');
    expect(
      needsFace.withFaceCheck(const FaceCheck(isRequired: true, isRegistered: true)).needsFaceRegistration,
      isFalse,
    );
  });

  test('not while switched off, logging out or logged out', () {
    expect(needsFace.switchedOff().needsFaceRegistration, isFalse);
    expect(needsFace.beginLogout().needsFaceRegistration, isFalse);
    expect(needsFace.loggedOut(expired: false).needsFaceRegistration, isFalse);
  });

  test('login and status carry face check; withFaceCheck keeps the rest and can switch photos on', () {
    final login = const Session(deviceId: 'dev-1', serverUrl: url).withLogin(
      token: 't',
      employee: employee,
      punchMode: PunchMode.auto,
      photoRequired: true,
      faceCheck: const FaceCheck(isRequired: true),
    );
    expect(login.faceCheck, const FaceCheck(isRequired: true));
    final status = login.withStatus(employee: employee, punchMode: PunchMode.auto, photoRequired: false);
    expect(status.faceCheck, FaceCheck.off, reason: 'a /status without face_check: off');
    final flagged = status.withFaceCheck(const FaceCheck(isRequired: true), photoRequired: true);
    expect((flagged.faceCheck, flagged.photoRequired, flagged.token), (const FaceCheck(isRequired: true), true, 't'));
  });

  test('Not now: remembered on the logged-out session until the next login', () {
    final declined = needsFace.loggedOut(expired: false, faceDeclined: true);
    expect((declined.isLoggedIn, declined.faceDeclined, declined.expired), (false, true, false));
    final again = declined.withLogin(token: 't2', employee: employee, punchMode: PunchMode.auto, photoRequired: false);
    expect(again.faceDeclined, isFalse);
    expect(needsFace.loggedOut(expired: true).faceDeclined, isFalse);
  });
}
```

In `test/core/storage/session_store_test.dart`, add at the end of `main()`:

```dart
  group('face check (face check §3.7)', () {
    const employee = Employee(id: 17, name: 'Ahmed Ali');
    const required = FaceCheck(isRequired: true);

    test('saved with the login and the status, and by saveFaceCheck; cleared on logout', () async {
      await store.load();
      await store.saveLogin(token: 't', employee: employee, punchMode: PunchMode.auto, faceCheck: required);
      expect((await store.load()).faceCheck, required);
      await store.saveEmployee(employee: employee, punchMode: PunchMode.auto);
      expect((await store.load()).faceCheck, FaceCheck.off);
      await store.saveFaceCheck(const FaceCheck(isRequired: true, isRegistered: true), photoRequired: true);
      final loaded = await store.load();
      expect(loaded.faceCheck, const FaceCheck(isRequired: true, isRegistered: true));
      expect(loaded.photoRequired, isTrue);
      await store.clearLogin();
      expect((await store.load()).faceCheck, FaceCheck.off);
    });

    test('nothing stored (the app before face check) or corrupt JSON → off, the rest is kept', () async {
      await store.load();
      await store.saveLogin(token: 't', employee: employee, punchMode: PunchMode.manual);
      kv.values.remove('face_check');
      expect((await store.load()).faceCheck, FaceCheck.off);
      kv.values['face_check'] = '{not json';
      final session = await store.load();
      expect(session.faceCheck, FaceCheck.off);
      expect(session.token, 't');
      expect(session.punchMode, PunchMode.manual);
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/core/session/session_test.dart test/core/storage/session_store_test.dart` → FAIL (`faceCheck`, `withFaceCheck`, `faceDeclined`, `saveFaceCheck` not defined).

- [ ] **Step 3: Implement `session.dart`.** Replace the whole file with:

```dart
import 'package:flutter/foundation.dart';

import '../api/api_models.dart';
import '../directory/company.dart';

/// Who is logged in, against which server (spec §5, §6.1), plus the company
/// settings cached from `/login` and `/status`.
@immutable
class Session {
  const Session({
    required this.deviceId,
    this.serverUrl,
    this.token,
    this.employee,
    this.punchMode = PunchMode.auto,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.expired = false,
    this.faceDeclined = false,
    this.company,
    this.accessSwitchedOff = false,
    this.loggingOut = false,
  });

  /// App-install UUID sent as `device.id` on login.
  final String deviceId;
  final String? serverUrl;
  final String? token;
  final Employee? employee;
  final PunchMode punchMode;

  /// `settings.photo_required` (spec §15): open the camera on every tap.
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §5.1).
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7).
  final FaceCheck faceCheck;

  /// The last session ended with a 401 (token revoked), not a logout.
  final bool expired;

  /// The last session ended with **Not now** on the face check consent screen: Login says
  /// "Ask HR about face check." (not kept across restarts).
  final bool faceDeclined;

  /// Company picked by code (TapIn360); null with a custom server URL.
  final Company? company;

  /// The server answered `403 access_switched_off` (TapIn360 switched the
  /// seat off): taps are blocked and the queue is paused until a `/status`
  /// succeeds again or the session ends.
  final bool accessSwitchedOff;

  /// Logout started: taps are refused while `POST /logout` runs, so none is
  /// stored and then discarded with the waiting taps.
  final bool loggingOut;

  bool get hasServer => serverUrl != null;
  bool get isLoggedIn => token != null && employee != null;

  /// Logged in and not switched off or logging out: a tap may be taken.
  bool get canTap => isLoggedIn && !accessSwitchedOff && !loggingOut;

  /// Face check is on for this employee and no face is registered: the router shows the
  /// registration flow instead of Home (face check §4.1). Not while switched off (Home explains
  /// that block) or logging out.
  bool get needsFaceRegistration =>
      isLoggedIn && !accessSwitchedOff && !loggingOut && faceCheck.needsRegistration;

  Session withServer(String url, {Company? company}) =>
      Session(deviceId: deviceId, serverUrl: url, company: company);

  /// Change company: back to the company screen.
  Session withoutServer() => Session(deviceId: deviceId);

  Session withLogin({
    required String token,
    required Employee employee,
    required PunchMode punchMode,
    required bool photoRequired,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck,
      company: company,
    );
  }

  /// A successful `/status` (also lifts [accessSwitchedOff]).
  Session withStatus({
    required Employee employee,
    required PunchMode punchMode,
    required bool photoRequired,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck,
      company: company,
      loggingOut: loggingOut,
    );
  }

  /// Face check changed without a `/status`: the face was registered, or a punch answered
  /// `face_registration_required` (face check §4). [photoRequired] when photos change with it.
  Session withFaceCheck(FaceCheck faceCheck, {bool? photoRequired}) =>
      _copy(faceCheck: faceCheck, photoRequired: photoRequired);

  Session switchedOff() => _copy(accessSwitchedOff: true);

  Session beginLogout() => _copy(loggingOut: true);

  /// A logged-out session has no face check; [faceDeclined]: ended by **Not now**.
  Session loggedOut({required bool expired, bool faceDeclined = false}) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      expired: expired,
      faceDeclined: faceDeclined,
      company: company,
    );
  }

  Session _copy({bool? accessSwitchedOff, bool? loggingOut, FaceCheck? faceCheck, bool? photoRequired}) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired ?? this.photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck ?? this.faceCheck,
      expired: expired,
      faceDeclined: faceDeclined,
      company: company,
      accessSwitchedOff: accessSwitchedOff ?? this.accessSwitchedOff,
      loggingOut: loggingOut ?? this.loggingOut,
    );
  }
}
```

- [ ] **Step 4: Implement `session_store.dart`.**
  - After `static const _kSites = 'sites';` add `static const _kFaceCheck = 'face_check';`.
  - In `_read`, after `sites: _decodeSites(await _kv.read(_kSites)),` add `faceCheck: _decodeFaceCheck(await _kv.read(_kFaceCheck)),`.
  - After `_decodeSites` add:
    ```dart
      /// Missing (the app before face check) or corrupt `face_check` → off (the rest is kept).
      static FaceCheck _decodeFaceCheck(String? json) {
        if (json == null) return FaceCheck.off;
        try {
          return FaceCheck.fromJson(jsonDecode(json));
        } on FormatException {
          return FaceCheck.off;
        }
      }
    ```
  - Replace `saveLogin` and `saveEmployee` with:
    ```dart
      Future<void> saveLogin({
        required String token,
        required Employee employee,
        required PunchMode punchMode,
        bool photoRequired = false,
        CheckinMethod checkinMethod = CheckinMethod.card,
        List<Site> sites = const [],
        FaceCheck faceCheck = FaceCheck.off,
      }) async {
        await _kv.write(_kToken, token);
        await saveEmployee(
          employee: employee,
          punchMode: punchMode,
          photoRequired: photoRequired,
          checkinMethod: checkinMethod,
          sites: sites,
          faceCheck: faceCheck,
        );
      }

      /// Employee and the company settings from `/login` or `/status`.
      Future<void> saveEmployee({
        required Employee employee,
        required PunchMode punchMode,
        bool photoRequired = false,
        CheckinMethod checkinMethod = CheckinMethod.card,
        List<Site> sites = const [],
        FaceCheck faceCheck = FaceCheck.off,
      }) async {
        await _kv.write(_kEmployee, jsonEncode(employee.toJson()));
        await _kv.write(_kPunchMode, punchMode.name);
        await _kv.write(_kPhotoRequired, '$photoRequired');
        await _kv.write(_kCheckinMethod, checkinMethod.wire);
        await _kv.write(_kSites, jsonEncode([for (final site in sites) site.toJson()]));
        await _kv.write(_kFaceCheck, jsonEncode(faceCheck.toJson()));
      }

      /// Face check changed without a `/status` (face registered, or a punch said registration is
      /// required); [photoRequired] when photos change with it.
      Future<void> saveFaceCheck(FaceCheck faceCheck, {bool? photoRequired}) async {
        await _kv.write(_kFaceCheck, jsonEncode(faceCheck.toJson()));
        if (photoRequired != null) await _kv.write(_kPhotoRequired, '$photoRequired');
      }
    ```
  - In `clearLogin`, after `await _kv.write(_kSites, null);` add `await _kv.write(_kFaceCheck, null);`.

- [ ] **Step 5: Run** `flutter test test/core/session/session_test.dart test/core/storage/session_store_test.dart` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A5: Session controller — face check from login / status, registration, Not now

**Files:** Modify `lib/core/session/session_controller.dart`. Test: `test/core/session/session_controller_test.dart`.

- [ ] **Step 1: Failing tests.** In `test/core/session/session_controller_test.dart` add `import 'dart:typed_data';` and, before the test `'logout calls POST /logout, discards waiting taps and clears the token'`, add:

```dart
  group('face check (face check §4.1)', () {
    final photo = Uint8List.fromList([0xFF, 0xD8, 1, 0xFF, 0xD9]);

    test('login and applyStatus carry face_check to the session and to storage', () async {
      await build(initial: const Session(deviceId: 'dev-1', serverUrl: base));
      adapter.handler = (_) => jsonResponse(200, {
        ...loginOk(),
        'settings': {
          'punch_mode': 'auto',
          'photo_required': true,
          'face_check': {'required': true, 'registered': false},
        },
      });
      await controller.login('041234567890', '1234');
      expect(controller.state.needsFaceRegistration, isTrue);
      expect((await storage.load()).faceCheck, const FaceCheck(isRequired: true));

      await controller.applyStatus(
        const StatusResult(
          employee: Employee(id: 17, name: 'Ahmed Ali'),
          state: AttendanceState.checkedOut,
          punchMode: PunchMode.auto,
          photoRequired: true,
          faceCheck: FaceCheck(isRequired: true, isRegistered: true),
        ),
      );
      expect(controller.state.needsFaceRegistration, isFalse);
      expect((await storage.load()).faceCheck.isRegistered, isTrue);
    });

    test('registerFace: POST /face/register with this device; success → registered, stored', () async {
      await build(initial: loggedIn);
      await controller.needFaceRegistration();
      adapter.handler = (_) => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
      final outcome = await controller.registerFace([photo, photo], localIp: '192.168.1.25');
      expect(outcome, isA<ApiOk<bool>>());
      expect(adapter.requests.single.uri.path, endsWith('/face/register'));
      expect(adapter.bodyOf(0)['app_version'], '1.0.0+1');
      expect(adapter.bodyOf(0)['device'], {'hardware_id': 'hw-1', 'local_ip': '192.168.1.25'});
      expect(controller.state.needsFaceRegistration, isFalse);
      expect((await storage.load()).faceCheck, const FaceCheck(isRequired: true, isRegistered: true));
    });

    test('registerFace refused: nothing changes; a 401 ends the session', () async {
      await build(initial: loggedIn);
      await controller.needFaceRegistration();
      adapter.handler = (_) => jsonResponse(
        422,
        errorBody('face_photos_differ', 'The two photos do not show the same face. Try again.'),
      );
      final refused = await controller.registerFace([photo, photo]);
      expect((refused as ApiRejected).code, 'face_photos_differ');
      expect(controller.state.needsFaceRegistration, isTrue);

      adapter.handler = (_) => jsonResponse(401, errorBody('invalid_token', 'Session revoked'));
      await controller.registerFace([photo, photo]);
      expect(controller.state.isLoggedIn, isFalse);
      expect(controller.state.expired, isTrue);
    });

    test('needFaceRegistration: required, not registered, photos on — stored', () async {
      await build(initial: loggedIn);
      await controller.needFaceRegistration();
      expect(controller.state.needsFaceRegistration, isTrue);
      expect(controller.state.photoRequired, isTrue);
      final stored = await storage.load();
      expect((stored.faceCheck, stored.photoRequired), (const FaceCheck(isRequired: true), true));
    });

    test('declineFaceCheck (Not now): logged out with "Ask HR", waiting taps kept for the next login', () async {
      await build(initial: loggedIn);
      await taps.insert(waitingTap(uuid: 'mine', employeeId: 17));
      adapter.handler = (_) => jsonResponse(200, {'ok': true});
      await controller.declineFaceCheck();
      expect(adapter.requests.single.uri.path, endsWith('/logout'));
      expect(controller.state.isLoggedIn, isFalse);
      expect(controller.state.faceDeclined, isTrue);
      expect(controller.state.expired, isFalse);
      expect((await storage.load()).token, isNull);
      expect(await taps.waitingCount(), 1);
      expect(queue.isPaused, isTrue);
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/core/session/session_controller_test.dart` → FAIL (`needFaceRegistration`, `registerFace`, `declineFaceCheck` not defined).

- [ ] **Step 3: Implement.** In `lib/core/session/session_controller.dart`:
  - add `import 'dart:typed_data';` after `import 'dart:async';`;
  - in `login`, add `faceCheck: value.faceCheck,` after `sites: value.sites,` in **both** the `_storage.saveLogin(…)` and the `state.withLogin(…)` calls;
  - in `applyStatus`, add `faceCheck: status.faceCheck,` after `sites: status.sites,` in **both** the `state.withStatus(…)` and the `_storage.saveEmployee(…)` calls;
  - after `applyStatus`, add:

```dart
  /// `POST /face/register` with the two photos of the guided registration (face check §4.1).
  /// Success: the face is registered (stored at once, so a restart does not ask again). A 401
  /// ends the session and a 403 `access_switched_off` blocks it, as for punches; the
  /// registration screen shows every other answer.
  Future<ApiOutcome<bool>> registerFace(List<Uint8List> photos, {String? localIp}) async {
    final device = await _device();
    final outcome = await _api.registerFace(
      photos: photos,
      appVersion: device.appVersion,
      hardwareId: device.hardwareId,
      localIp: localIp,
    );
    switch (outcome) {
      case ApiOk() when state.isLoggedIn:
        const registered = FaceCheck(isRequired: true, isRegistered: true);
        state = state.withFaceCheck(registered);
        await _storage.saveFaceCheck(registered);
      case ApiRejected(isUnauthorized: true):
        await expire();
      case ApiRejected(isSwitchedOff: true):
        await switchOff();
      default:
        break;
    }
    return outcome;
  }

  /// A punch was answered `face_registration_required` and `/status` could not confirm it:
  /// the punch answer is enough to open the registration flow (face check §4.2). Face check
  /// needs the photo.
  Future<void> needFaceRegistration() async {
    if (!state.isLoggedIn) return;
    const required = FaceCheck(isRequired: true);
    state = state.withFaceCheck(required, photoRequired: true);
    await _storage.saveFaceCheck(required, photoRequired: true);
  }

  /// Face check consent → **Not now** (face check §4.1): logs out without the discard question.
  /// Waiting taps are this employee's: they are kept and sent after the next login (another
  /// employee's login closes them, as always).
  Future<void> declineFaceCheck() async {
    _queue.pause();
    if (state.isLoggedIn) state = state.beginLogout();
    if (state.token != null) await _api.logout();
    await _storage.clearLogin();
    state = state.loggedOut(expired: false, faceDeclined: true);
  }
```

- [ ] **Step 4: Run** `flutter test test/core/session/session_controller_test.dart` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`; `flutter test test/core` → all pass.

---

### Task A6: Liveness checks (pure Dart) and eye probabilities from ML Kit

**Files:** Create `lib/core/face/face_liveness.dart`. Modify `lib/core/photo/face_quality.dart`, `lib/core/photo/mlkit_face_finder.dart`, `test/helpers/face_fixtures.dart`. Test: create `test/core/face/face_liveness_test.dart`.

- [ ] **Step 1: Eye probabilities on the made-up faces.** In `test/helpers/face_fixtures.dart`, replace the `face(...)` function (doc comment included) with:

```dart
/// A synthetic face: centred, 50 % of the width, looking straight at the
/// camera, all landmarks where a real face has them. Pass [box] to move or
/// resize it (landmarks follow the box) and [without] to drop landmarks.
/// [eyes] sets both eye-open probabilities (null: classification off);
/// [leftEye] / [rightEye] set one of them.
FaceInfo face({
  Rect box = const Rect.fromLTWH(120, 170, 240, 300),
  double? yaw = 0,
  double? roll = 0,
  double? pitch = 0,
  Set<FaceLandmarkKind> without = const {},
  Map<FaceLandmarkKind, Offset> moved = const {},
  double? eyes,
  double? leftEye,
  double? rightEye,
}) {
  Offset at(double fx, double fy) => Offset(box.left + fx * box.width, box.top + fy * box.height);
  final marks = {
    FaceLandmarkKind.leftEye: at(0.32, 0.38),
    FaceLandmarkKind.rightEye: at(0.68, 0.38),
    FaceLandmarkKind.noseBase: at(0.5, 0.62),
    FaceLandmarkKind.leftMouth: at(0.36, 0.78),
    FaceLandmarkKind.rightMouth: at(0.64, 0.78),
    FaceLandmarkKind.bottomMouth: at(0.5, 0.84),
  }..addAll(moved);
  marks.removeWhere((kind, _) => without.contains(kind));
  return FaceInfo(
    box: box,
    yaw: yaw,
    roll: roll,
    pitch: pitch,
    landmarks: marks,
    leftEyeOpen: leftEye ?? eyes,
    rightEyeOpen: rightEye ?? eyes,
  );
}
```

- [ ] **Step 2: Failing test.** Create `test/core/face/face_liveness_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/face/face_liveness.dart';
import 'package:nfc_attendance/core/photo/face_quality.dart';

import '../../helpers/face_fixtures.dart';

void main() {
  group('BlinkDetector', () {
    test('open → closed → open is a blink', () {
      final blink = BlinkDetector();
      expect(blink.add(face(eyes: 0.95)), isFalse);
      expect(blink.add(face(eyes: 0.05)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isTrue);
      expect(blink.blinked, isTrue);
    });

    test('closed eyes first (a picture with closed eyes) must open, close and open again', () {
      final blink = BlinkDetector();
      expect(blink.add(face(eyes: 0.1)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isFalse, reason: 'first open: the blink has not started');
      expect(blink.add(face(eyes: 0.1)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isTrue);
    });

    test('open at a mean ≥ 0.6, closed at ≤ 0.3; a squint in between counts as neither', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.6));
      blink.add(face(eyes: 0.45));
      expect(blink.add(face(eyes: 0.6)), isFalse, reason: 'never closed');
      blink.add(face(eyes: 0.3));
      expect(blink.add(face(eyes: 0.59)), isFalse, reason: 'not open enough yet');
      expect(blink.add(face(eyes: 0.6)), isTrue);
    });

    test('a wink (one eye closed) is not a blink', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.95));
      blink.add(face(leftEye: 0.02, rightEye: 0.97));
      expect(blink.add(face(eyes: 0.95)), isFalse);
    });

    test('frames without both eye probabilities are skipped', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.95));
      blink.add(face());
      blink.add(face(eyes: 0.05));
      blink.add(face(leftEye: 0.9));
      expect(blink.add(face(eyes: 0.95)), isTrue);
    });

    test('reset starts over', () {
      final blink = BlinkDetector()
        ..add(face(eyes: 0.95))
        ..add(face(eyes: 0.05))
        ..reset();
      expect(blink.add(face(eyes: 0.95)), isFalse);
      expect(blink.blinked, isFalse);
    });
  });

  group('HeadTurnDetector', () {
    test('a turn past 25° to one side, then past 25° to the other side', () {
      final turns = HeadTurnDetector();
      expect(turns.add(10), isFalse);
      expect(turns.add(24.9), isFalse);
      expect(turns.add(25), isTrue);
      expect(turns.firstTurnDone, isTrue);
      expect(turns.add(40), isFalse, reason: 'the same side again');
      expect(turns.add(-24.9), isFalse);
      expect(turns.add(-25), isTrue);
      expect(turns.done, isTrue);
    });

    test('either side may come first (front cameras mirror differently)', () {
      final turns = HeadTurnDetector();
      expect(turns.add(-30), isTrue);
      expect(turns.add(30), isTrue);
      expect(turns.done, isTrue);
    });

    test('no yaw measured: skipped', () {
      final turns = HeadTurnDetector();
      expect(turns.add(null), isFalse);
      expect(turns.firstTurnDone, isFalse);
    });
  });

  group('RegistrationGuide', () {
    GuideEvent frame(RegistrationGuide guide, [FaceInfo? one]) =>
        guide.onFrame(one == null ? const [] : [one], photoSize);

    /// Photo 1 taken: the guide waits for the blink.
    RegistrationGuide atBlink() {
      final guide = RegistrationGuide();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.9));
      return guide..photoTaken();
    }

    /// Both photos taken: the guide waits for the head turns.
    RegistrationGuide atTurns() {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      frame(guide, face(eyes: 0.9));
      return guide..photoTaken();
    }

    test('look straight → photo 1 → blink → photo 2 → left → right → done', () {
      final guide = RegistrationGuide();
      expect((guide.step, guide.stepNumber), (GuideStep.lookStraight, 1));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'two steady good frames');
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'waiting for the photo');
      guide.photoTaken();
      expect((guide.step, guide.stepNumber), (GuideStep.blink, 2));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.05)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'eyes open again, face straight');
      guide.photoTaken();
      expect((guide.step, guide.stepNumber), (GuideStep.turnLeft, 3));
      expect(frame(guide, face(yaw: 12)), GuideEvent.none);
      expect(frame(guide, face(yaw: 31)), GuideEvent.advanced);
      expect((guide.step, guide.stepNumber), (GuideStep.turnRight, 4));
      expect(frame(guide, face(yaw: 0)), GuideEvent.none);
      expect(frame(guide, face(yaw: -28)), GuideEvent.advanced);
      expect((guide.step, guide.stepNumber), (GuideStep.done, 4));
      expect(frame(guide, face()), GuideEvent.none);
    });

    test('look straight waits for a good face two frames in a row', () {
      final guide = RegistrationGuide();
      expect(frame(guide, face(yaw: 30)), GuideEvent.none, reason: 'turned');
      expect(frame(guide, face()), GuideEvent.none);
      expect(frame(guide, farFaceScan.faces.single), GuideEvent.none, reason: 'too far: steadiness lost');
      expect(frame(guide, face()), GuideEvent.none);
      expect(frame(guide, face()), GuideEvent.capture);
    });

    test('after the blink, photo 2 waits for a straight face', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9, yaw: 30)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
    });

    test('one frame without a face is tolerated', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'the blink survived one missed frame');
    });

    test('two frames without a face restart the step: the blink starts over', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide), GuideEvent.none);
      expect(frame(guide), GuideEvent.restarted);
      expect(guide.step, GuideStep.blink);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'open again, but the blink restarted');
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
    });

    test('two faces count as a lost face', () {
      final guide = RegistrationGuide();
      frame(guide, face());
      expect(guide.onFrame(twoFacesScan.faces, photoSize), GuideEvent.none);
      expect(guide.onFrame(twoFacesScan.faces, photoSize), GuideEvent.restarted);
      expect(frame(guide, face()), GuideEvent.none, reason: 'steady again from zero');
      expect(frame(guide, face()), GuideEvent.capture);
    });

    test('a lost face during the second turn keeps the first turn', () {
      final guide = atTurns();
      expect(frame(guide, face(yaw: 30)), GuideEvent.advanced);
      frame(guide);
      expect(frame(guide), GuideEvent.restarted);
      expect(guide.step, GuideStep.turnRight);
      expect(frame(guide, face(yaw: -30)), GuideEvent.advanced);
      expect(guide.step, GuideStep.done);
    });

    test('a refused photo restarts its step', () {
      final guide = RegistrationGuide();
      frame(guide, face());
      expect(frame(guide, face()), GuideEvent.capture);
      guide.photoRefused();
      expect(guide.step, GuideStep.lookStraight);
      expect(frame(guide, face()), GuideEvent.none, reason: 'steady again from zero');
      expect(frame(guide, face()), GuideEvent.capture);
      guide.photoTaken();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
      guide.photoRefused();
      expect(guide.step, GuideStep.blink);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'a new blink is needed');
    });

    test('a still picture never passes the blink step', () {
      final guide = atBlink();
      for (var i = 0; i < 50; i++) {
        expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      }
      expect(guide.step, GuideStep.blink);
    });
  });
}
```

- [ ] **Step 3: Run** `flutter test test/core/face/face_liveness_test.dart` → FAIL (`face_liveness.dart` missing; `leftEyeOpen` not a parameter of `FaceInfo`).

- [ ] **Step 4: Eye probabilities on `FaceInfo`.** In `lib/core/photo/face_quality.dart`, replace the `FaceInfo` constructor line

```dart
  const FaceInfo({required this.box, this.yaw, this.roll, this.pitch, this.landmarks = const {}});
```

with

```dart
  const FaceInfo({
    required this.box,
    this.yaw,
    this.roll,
    this.pitch,
    this.landmarks = const {},
    this.leftEyeOpen,
    this.rightEyeOpen,
  });
```

and after `final Map<FaceLandmarkKind, Offset> landmarks;` add:

```dart

  /// Probability (0–1) that each eye is open (ML Kit classification, face check blink). Null
  /// when not measured. The photo rule never uses them.
  final double? leftEyeOpen;
  final double? rightEyeOpen;
```

- [ ] **Step 5: Create `lib/core/face/face_liveness.dart`:**

```dart
import 'dart:ui';

import '../photo/face_quality.dart';

// Live-face checks of face check (spec §2 D6, §4): a blink, and a head turn to each side, from
// the faces ML Kit finds in the live preview frames. Pure Dart (no ML Kit or camera types), like
// [evaluateFaces], so they are tested with made-up faces.

/// Mean eye-open probability (both eyes) at or above which the eyes count as open, and at or
/// below which they count as closed. The gap keeps a half-open squint from counting either way;
/// the mean of both eyes means a wink is not a blink.
const eyesOpenAt = 0.6;
const eyesClosedAt = 0.3;

/// Head yaw (degrees) that counts as a turn: past the 20° the photo rule still calls "facing the
/// camera" ([maxYawDegrees]), so a straight face is never a turn.
const turnDegrees = 25.0;

/// Frames in a row with no face (or two faces) after which the current step starts again. One
/// missed frame is common (motion blur during a blink or a turn); two are a lost face.
const lostFaceFrames = 2;

/// Good frames in a row before the "Look straight" photo is taken (the head has stopped moving).
const steadyFrames = 2;

/// The face the checks follow: the largest one (the photo rule already refuses a second face).
FaceInfo? mainFace(List<FaceInfo> faces) =>
    faces.isEmpty ? null : faces.reduce((a, b) => a.box.width >= b.box.width ? a : b);

enum _Eyes { waitingOpen, open, closed, blinked }

/// Eyes open → closed → open again. Starting from open means a picture of a face with closed
/// eyes never passes, and a still picture never blinks. Frames without both probabilities are
/// skipped.
class BlinkDetector {
  _Eyes _eyes = _Eyes.waitingOpen;

  bool get blinked => _eyes == _Eyes.blinked;

  /// Feeds one frame's face; true once the blink is complete (and from then on).
  bool add(FaceInfo face) {
    final left = face.leftEyeOpen;
    final right = face.rightEyeOpen;
    if (left == null || right == null || blinked) return blinked;
    final mean = (left + right) / 2;
    final open = mean >= eyesOpenAt;
    final closed = mean <= eyesClosedAt;
    _eyes = switch (_eyes) {
      _Eyes.waitingOpen when open => _Eyes.open,
      _Eyes.open when closed => _Eyes.closed,
      _Eyes.closed when open => _Eyes.blinked,
      final same => same,
    };
    return blinked;
  }

  void reset() => _eyes = _Eyes.waitingOpen;
}

/// One head turn past [turnDegrees] to either side, then one past it to the other side.
///
/// ML Kit's yaw sign depends on whether the camera mirrors its frames (the Android front camera
/// does not, the iPhone one does), so "left" cannot be told from "right" reliably: the first turn
/// may go either way and the second must go the other way. Whoever follows "left, then right"
/// passes on both platforms.
class HeadTurnDetector {
  /// Sign of the first turn; 0 before it.
  int _side = 0;
  bool _done = false;

  bool get firstTurnDone => _side != 0;
  bool get done => _done;

  /// Feeds one frame's yaw (null: not measured, skipped). True when this frame completed a turn.
  bool add(double? yaw) {
    if (yaw == null || _done) return false;
    if (_side == 0) {
      if (yaw.abs() < turnDegrees) return false;
      _side = yaw > 0 ? 1 : -1;
      return true;
    }
    if (yaw * _side > -turnDegrees) return false;
    _done = true;
    return true;
  }
}

/// The four registration steps (face check §4.1), in order; [done] once all passed.
enum GuideStep { lookStraight, blink, turnLeft, turnRight, done }

/// What the registration camera does after a frame.
enum GuideEvent {
  /// Nothing new: keep sending frames.
  none,

  /// Take a photo now (after "Look straight", and after the blink); report back with
  /// [RegistrationGuide.photoTaken] or [RegistrationGuide.photoRefused].
  capture,

  /// The face was lost: the current step starts again.
  restarted,

  /// A head turn passed: on to the next step (or [GuideStep.done]).
  advanced,
}

/// "Look straight" → photo 1 → "Blink" → photo 2 → "Turn your head left" → "Turn your head
/// right" (face check §4.1), fed the faces of each live frame. A lost face ([lostFaceFrames]
/// frames in a row with no face or two faces) restarts the current step.
class RegistrationGuide {
  static const stepCount = 4;

  GuideStep _step = GuideStep.lookStraight;
  final _blink = BlinkDetector();
  final _turns = HeadTurnDetector();
  int _steady = 0;
  int _lost = 0;
  bool _waitingForPhoto = false;

  GuideStep get step => _step;

  /// 1 to [stepCount], for "Step n of 4".
  int get stepNumber => _step == GuideStep.done ? stepCount : _step.index + 1;

  /// One live frame: the faces found in it and the frame's upright size.
  GuideEvent onFrame(List<FaceInfo> faces, Size imageSize) {
    if (_step == GuideStep.done || _waitingForPhoto) return GuideEvent.none;
    final quality = evaluateFaces(faces, imageSize);
    if (quality == FaceQuality.noFace || quality == FaceQuality.tooManyFaces) {
      if (++_lost < lostFaceFrames) return GuideEvent.none;
      _restartStep();
      return GuideEvent.restarted;
    }
    _lost = 0;
    final face = mainFace(faces)!;
    switch (_step) {
      case GuideStep.lookStraight:
        _steady = quality == FaceQuality.ok ? _steady + 1 : 0;
        return _steady >= steadyFrames ? _capture() : GuideEvent.none;
      case GuideStep.blink:
        _blink.add(face);
        return _blink.blinked && quality == FaceQuality.ok ? _capture() : GuideEvent.none;
      case GuideStep.turnLeft || GuideStep.turnRight:
        if (!_turns.add(face.yaw)) return GuideEvent.none;
        _step = _turns.done ? GuideStep.done : GuideStep.turnRight;
        return GuideEvent.advanced;
      case GuideStep.done:
        return GuideEvent.none;
    }
  }

  /// The photo asked for passed the photo rule: next step.
  void photoTaken() {
    _waitingForPhoto = false;
    _lost = 0;
    _step = _step == GuideStep.lookStraight ? GuideStep.blink : GuideStep.turnLeft;
  }

  /// The photo asked for failed the photo rule (or could not be taken): its step starts again.
  void photoRefused() {
    _waitingForPhoto = false;
    _restartStep();
  }

  GuideEvent _capture() {
    _waitingForPhoto = true;
    return GuideEvent.capture;
  }

  /// A turn has nothing to restart: it passes the moment the yaw is past [turnDegrees].
  void _restartStep() {
    _lost = 0;
    _steady = 0;
    if (_step == GuideStep.blink) _blink.reset();
  }
}
```

- [ ] **Step 6: ML Kit reports the eyes when asked.** In `lib/core/photo/mlkit_face_finder.dart`, replace:

```dart
/// Google ML Kit face detection, offline on the phone (spec §15.3).
///
/// Accurate mode: ML Kit only guarantees the head yaw (Euler Y) there.
/// Landmarks on: the rule needs the eyes, nose base and mouth. Classification
/// (eyes open) stays off: glasses, glare and low light make it unreliable, and
/// a wrong "eyes closed" would block the person's attendance.
class MlKitFaceFinder implements FaceFinder {
  final FaceDetector _detector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.accurate,
      enableLandmarks: true,
      minFaceSize: detectorMinFaceWidth,
    ),
  );
```

with:

```dart
/// Google ML Kit face detection, offline on the phone (spec §15.3).
///
/// Accurate mode: ML Kit only guarantees the head yaw (Euler Y) there.
/// Landmarks on: the rule needs the eyes, nose base and mouth. Classification
/// (eyes open) only with [eyes], for the face check blink (face check §4):
/// glasses, glare and low light make it unreliable, so the photo rule never
/// uses it and the check-in camera unlocks its shutter when no blink is seen.
class MlKitFaceFinder implements FaceFinder {
  MlKitFaceFinder({bool eyes = false})
    : _detector = FaceDetector(
        options: FaceDetectorOptions(
          performanceMode: FaceDetectorMode.accurate,
          enableLandmarks: true,
          enableClassification: eyes,
          minFaceSize: detectorMinFaceWidth,
        ),
      );

  final FaceDetector _detector;
```

and in `_infos`, after `pitch: face.headEulerAngleX,` add:

```dart
        leftEyeOpen: face.leftEyeOpenProbability,
        rightEyeOpen: face.rightEyeOpenProbability,
```

- [ ] **Step 7: Run** `flutter test test/core/face/face_liveness_test.dart test/core/photo` → PASS (the existing face-quality and photo-processor tests are unchanged).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A7: Queue database v4 — tries left, face review, requeue, `face` on old waiting punches

**Files:** Modify `lib/core/queue/tap_record.dart`, `lib/core/queue/tap_store.dart`, `lib/core/queue/sqlite_tap_store.dart`, `lib/core/queue/punch_queue.dart`, `test/core/queue/punch_queue_test.dart` (`SlowPruneStore`). Tests: `test/core/queue/sqlite_tap_store_test.dart`, `test/core/queue/punch_queue_test.dart`.

- [ ] **Step 1: Failing tests.** At the end of `main()` in `test/core/queue/sqlite_tap_store_test.dart`, add:

```dart
  group('face check (database v4)', () {
    test('a face_mismatch refusal keeps tries_left; a sent tap keeps face_review', () async {
      await store.insert(waitingTap(uuid: 'a'));
      await store.insert(waitingTap(uuid: 'b'));
      await store.markRejected('a', code: 'face_mismatch', message: "Your face doesn't match.", triesLeft: 0);
      await store.markSent('b', result: 'check_in', message: 'ok', faceReview: true);
      final a = (await store.byUuid('a'))!;
      expect((a.status, a.resultCode, a.triesLeft, a.faceReview), (TapStatus.rejected, 'face_mismatch', 0, false));
      final b = (await store.byUuid('b'))!;
      expect((b.status, b.triesLeft, b.faceReview), (TapStatus.sent, null, true));
    });

    test('every other answer: no tries_left, no face_review', () async {
      await store.insert(waitingTap(uuid: 'a'));
      await store.insert(waitingTap(uuid: 'b'));
      await store.markRejected('a', code: 'too_soon', message: 'no');
      await store.markSent('b', result: 'check_in', message: 'ok');
      expect((await store.byUuid('a'))!.triesLeft, isNull);
      expect((await store.byUuid('b'))!.faceReview, isFalse);
    });

    test('requeue: the refused tap waits again with its new photo, in its old place', () async {
      await store.insert(waitingTap(uuid: 'a'));
      await store.markRejected('a', code: 'face_mismatch', message: 'no', triesLeft: 1);
      await store.insert(waitingTap(uuid: 'b'));
      final newPhoto = {'mime': 'image/jpeg', 'data': 'AAAA', 'taken_at': '2026-11-29T09:00:00+03:00', 'faces': 1};
      final request = {...(await store.byUuid('a'))!.request, 'photo': newPhoto, 'face': {'blink': true}};
      await store.requeue('a', request: request);
      final a = (await store.byUuid('a'))!;
      expect(a.status, TapStatus.waiting);
      expect((a.resultCode, a.resultMessage, a.triesLeft), (null, null, null));
      expect(a.request['photo'], newPhoto);
      expect(a.request['face'], {'blink': true});
      expect((await store.oldestWaiting())!.clientUuid, 'a', reason: 'it keeps its place before b');
      expect(await store.waitingCount(), 2);
      expect(await store.recent(), hasLength(2), reason: 'no second row for the same tap');
    });

    test('a version 3 database gets the face columns; its waiting punches get "face": {"blink": false}', () async {
      final dir = await Directory.systemTemp.createTemp('taps');
      final path = '${dir.path}/v3.db';
      final v3 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 3,
          onCreate: (db, _) => db.execute(
            'CREATE TABLE taps (id INTEGER PRIMARY KEY AUTOINCREMENT, client_uuid TEXT NOT NULL UNIQUE, '
            'request TEXT NOT NULL, status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT, '
            'created_at TEXT NOT NULL, result_code TEXT, result_message TEXT, employee_id INTEGER, '
            'result_site TEXT, result_time TEXT, server_errors INTEGER NOT NULL DEFAULT 0, '
            'first_server_error_at TEXT)',
          ),
        ),
      );
      Future<int> row(String uuid, String status) => v3.insert('taps', {
        'client_uuid': uuid,
        'request': '{"client_uuid":"$uuid","card_uid":"04","action":"auto","offline":true}',
        'status': status,
        'created_at': DateTime.utc(2026, 11, 28).toIso8601String(),
      });
      await row('old', 'waiting');
      await row('sent', 'sent');
      await v3.close();

      final upgraded = await SqliteTapStore.open(factory: databaseFactoryFfi, path: path);
      final old = (await upgraded.byUuid('old'))!;
      expect(old.request['face'], {'blink': false});
      expect(old.request['offline'], isTrue, reason: 'nothing else in the punch changes');
      expect((old.status, old.faceReview, old.triesLeft), (TapStatus.waiting, false, null));
      expect((await upgraded.byUuid('sent'))!.request.containsKey('face'), isFalse, reason: 'never sent again');
      await upgraded.markRejected('old', code: 'face_mismatch', message: '', triesLeft: 1);
      expect((await upgraded.byUuid('old'))!.triesLeft, 1);
      await upgraded.close();
      await dir.delete(recursive: true);
    });
  });
```

In `test/core/queue/punch_queue_test.dart`, add at the end of `main()`:

```dart
  test('face check: face_review of a 200 and tries_left of a face_mismatch reach the store', () async {
    await store.insert(waitingTap(uuid: 'a'));
    await store.insert(waitingTap(uuid: 'b'));
    sender.answers['a'] = [
      const ApiRejected(
        status: 422,
        code: 'face_mismatch',
        message: "Your face doesn't match.",
        details: {'code': 'face_mismatch', 'message': "Your face doesn't match.", 'tries_left': 1},
      ),
    ];
    sender.answers['b'] = [const ApiOk(PunchResult(result: 'check_in', message: 'Checked in', faceReview: true))];
    await queue.flush();
    final a = (await store.byUuid('a'))!;
    expect((a.status, a.resultCode, a.triesLeft), (TapStatus.rejected, 'face_mismatch', 1));
    expect((await store.byUuid('b'))!.faceReview, isTrue);
  });
```

- [ ] **Step 2: Run** `flutter test test/core/queue` → FAIL (`triesLeft`, `faceReview`, `requeue` not defined).

- [ ] **Step 3: `TapRecord`.** In `lib/core/queue/tap_record.dart`, in the constructor after `this.firstServerErrorAt,` add `this.triesLeft,` and `this.faceReview = false,`; after `final DateTime? resultTime;` add:

```dart

  /// A `face_mismatch` refusal: tries the server still refuses before the next mismatch is saved
  /// for HR review (0 = the next one is). Null for every other answer (face check §3.4).
  final int? triesLeft;

  /// Sent, but the face did not match: saved for HR review (face check §3.4).
  final bool faceReview;
```

- [ ] **Step 4: `TapStore`.** In `lib/core/queue/tap_store.dart`, replace:

```dart
  /// [site] and [time] come from the `200` answer (History, Home "last tap").
  Future<void> markSent(
    String clientUuid, {
    required String result,
    required String message,
    String? site,
    DateTime? time,
  });

  /// The newest sent tap, or null.
  Future<TapRecord?> lastSent();
  Future<void> markRejected(String clientUuid, {required String code, required String message});
```

with:

```dart
  /// [site] and [time] come from the `200` answer (History, Home "last tap"); [faceReview] from
  /// its `face_review` (face check §3.4).
  Future<void> markSent(
    String clientUuid, {
    required String result,
    required String message,
    String? site,
    DateTime? time,
    bool faceReview = false,
  });

  /// The newest sent tap, or null.
  Future<TapRecord?> lastSent();

  /// [triesLeft]: `tries_left` of a `face_mismatch` refusal (face check §3.4).
  Future<void> markRejected(String clientUuid, {required String code, required String message, int? triesLeft});

  /// Face check **Try again** (face check §4.2): a tap refused with `face_mismatch` waits again
  /// with [request] (its new photo), its result cleared. It keeps its row, so History shows one
  /// tap and the tap keeps its place in the queue.
  Future<void> requeue(String clientUuid, {required Map<String, Object?> request});
```

- [ ] **Step 5: `SqliteTapStore`.** In `lib/core/queue/sqlite_tap_store.dart`:
  - `OpenDatabaseOptions(version: 3, …)` → `OpenDatabaseOptions(version: 4, …)`.
  - In `_create`, replace `        first_server_error_at TEXT` + newline + `      )''');` with:
    ```dart
            first_server_error_at TEXT,
            tries_left INTEGER,
            face_review INTEGER NOT NULL DEFAULT 0
          )''');
    ```
  - Replace the `_upgrade` doc comment and method with:
    ```dart
      /// v2 (TapIn360 design): site and server time of sent taps.
      /// v3: server-error count and first server-error time (undeliverable cap).
      /// v4 (face check §3.4): `tries_left` and `face_review`, and every waiting punch stored by the
      /// app before face check gets `"face": {"blink": false}`. Without it a server with face check
      /// on would refuse the punch as `update_app` (an old app) and the tap would be lost; with it
      /// the server matches its photo like any other offline tap (D7).
      static Future<void> _upgrade(Database db, int from, int to) async {
        if (from < 2) {
          await db.execute('ALTER TABLE $_table ADD COLUMN result_site TEXT');
          await db.execute('ALTER TABLE $_table ADD COLUMN result_time TEXT');
        }
        if (from < 3) {
          await db.execute('ALTER TABLE $_table ADD COLUMN server_errors INTEGER NOT NULL DEFAULT 0');
          await db.execute('ALTER TABLE $_table ADD COLUMN first_server_error_at TEXT');
        }
        if (from < 4) {
          await db.execute('ALTER TABLE $_table ADD COLUMN tries_left INTEGER');
          await db.execute('ALTER TABLE $_table ADD COLUMN face_review INTEGER NOT NULL DEFAULT 0');
          final rows = await db.query(
            _table,
            columns: ['id', 'request'],
            where: 'status = ?',
            whereArgs: [TapStatus.waiting.name],
          );
          for (final row in rows) {
            final request = jsonDecode(row['request'] as String) as Map<String, Object?>;
            request['face'] = {'blink': false};
            await db.update(_table, {'request': jsonEncode(request)}, where: 'id = ?', whereArgs: [row['id']]);
          }
        }
      }
    ```
  - Replace `markSent`, `markRejected` and `_finish` (from `  @override\n  Future<void> markSent(` down to the end of `_finish`, keeping `lastSent` between them as it is) so they read:
    ```dart
      @override
      Future<void> markSent(
        String clientUuid, {
        required String result,
        required String message,
        String? site,
        DateTime? time,
        bool faceReview = false,
      }) => _finish(clientUuid, TapStatus.sent, result, message, site: site, time: time, faceReview: faceReview);
    ```
    (`lastSent` unchanged)
    ```dart
      @override
      Future<void> markRejected(String clientUuid, {required String code, required String message, int? triesLeft}) =>
          _finish(clientUuid, TapStatus.rejected, code, message, triesLeft: triesLeft);

      /// Finished rows keep only the photo metadata: the bytes were for resends,
      /// and History does not show them (keeps the table small).
      Future<void> _finish(
        String clientUuid,
        TapStatus status,
        String code,
        String message, {
        String? site,
        DateTime? time,
        int? triesLeft,
        bool faceReview = false,
      }) async {
        await _db.transaction((txn) async {
          final rows = await txn.query(
            _table,
            columns: ['request'],
            where: 'client_uuid = ?',
            whereArgs: [clientUuid],
          );
          if (rows.isEmpty) return;
          final request = jsonDecode(rows.first['request'] as String) as Map<String, Object?>;
          final photo = request['photo'];
          if (photo is Map<String, Object?>) photo.remove('data');
          await txn.rawUpdate(
            'UPDATE $_table SET status = ?, result_code = ?, result_message = ?, request = ?, '
            'result_site = ?, result_time = ?, tries_left = ?, face_review = ?, attempts = attempts + 1 '
            'WHERE client_uuid = ?',
            [
              status.name,
              code,
              message,
              jsonEncode(request),
              site,
              time?.toUtc().toIso8601String(),
              triesLeft,
              faceReview ? 1 : 0,
              clientUuid,
            ],
          );
        });
        _changed();
      }

      @override
      Future<void> requeue(String clientUuid, {required Map<String, Object?> request}) async {
        await _db.update(
          _table,
          {
            'status': TapStatus.waiting.name,
            'request': jsonEncode(request),
            'result_code': null,
            'result_message': null,
            'tries_left': null,
          },
          where: 'client_uuid = ?',
          whereArgs: [clientUuid],
        );
        _changed();
      }
    ```
  - In `_fromRow`, after `firstServerErrorAt: …,` add:
    ```dart
          triesLeft: row['tries_left'] as int?,
          faceReview: row['face_review'] == 1,
    ```

- [ ] **Step 6: `PunchQueue`.** In `lib/core/queue/punch_queue.dart`, in `_drain`:
  - in the `case ApiOk(:final value):` call, after `time: value.time,` add `faceReview: value.faceReview,`;
  - replace
    ```dart
            case ApiRejected(:final code, :final message):
              await _store.markRejected(tap.clientUuid, code: code, message: message);
    ```
    with
    ```dart
            case ApiRejected(:final code, :final message, :final details):
              await _store.markRejected(
                tap.clientUuid,
                code: code,
                message: message,
                triesLeft: switch (details['tries_left']) {
                  final int left => left,
                  _ => null,
                },
              );
    ```

- [ ] **Step 7: The test store that wraps the real one.** In `test/core/queue/punch_queue_test.dart` (`SlowPruneStore`), replace:

```dart
  @override
  Future<void> markSent(
    String clientUuid, {
    required String result,
    required String message,
    String? site,
    DateTime? time,
  }) => inner.markSent(clientUuid, result: result, message: message, site: site, time: time);
  @override
  Future<TapRecord?> lastSent() => inner.lastSent();
  @override
  Future<void> markRejected(String clientUuid, {required String code, required String message}) =>
      inner.markRejected(clientUuid, code: code, message: message);
```

with:

```dart
  @override
  Future<void> markSent(
    String clientUuid, {
    required String result,
    required String message,
    String? site,
    DateTime? time,
    bool faceReview = false,
  }) => inner.markSent(clientUuid, result: result, message: message, site: site, time: time, faceReview: faceReview);
  @override
  Future<TapRecord?> lastSent() => inner.lastSent();
  @override
  Future<void> markRejected(String clientUuid, {required String code, required String message, int? triesLeft}) =>
      inner.markRejected(clientUuid, code: code, message: message, triesLeft: triesLeft);
  @override
  Future<void> requeue(String clientUuid, {required Map<String, Object?> request}) =>
      inner.requeue(clientUuid, request: request);
```

- [ ] **Step 8: Run** `flutter test test/core/queue` → PASS (the v1 → and v2 → upgrade tests still pass: they upgrade through v4).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A8: `face` on every punch; Try again resends the same tap

**Files:** Modify `lib/core/photo/punch_photo.dart`, `lib/core/tap/punch_body.dart`, `lib/core/tap/tap_outcome.dart`, `lib/core/tap/tap_service.dart`. Test: `test/core/tap/tap_service_test.dart`.

- [ ] **Step 1: Failing tests.** Add at the end of `main()` in `test/core/tap/tap_service_test.dart` (it already imports `dart:typed_data`, `ApiRejected`, `PunchPhoto`, `TapStatus` and `waitingTap`):

```dart
  group('face check (face check §4.2)', () {
    final photo = PunchPhoto(
      jpeg: Uint8List.fromList([0xFF, 0xD8, 1, 2, 0xFF, 0xD9]),
      takenAt: DateTime.utc(2026, 11, 17, 6, 2, 15),
      faces: 1,
    );
    final blinked = photo.withBlink();
    final retake = PunchPhoto(
      jpeg: Uint8List.fromList([0xFF, 0xD8, 7, 7, 0xFF, 0xD9]),
      takenAt: DateTime.utc(2026, 11, 17, 6, 2, 40),
      faces: 1,
    ).withBlink();
    ApiRejected<PunchResult> mismatch(int triesLeft) => ApiRejected(
      status: 422,
      code: 'face_mismatch',
      message: "Your face doesn't match. Face the camera in good light and try again.",
      details: {'code': 'face_mismatch', 'tries_left': triesLeft},
    );

    Future<TapRejected> refusedTap() async {
      answer = (_) => mismatch(1);
      return await service.handle('A', mode: PunchMode.auto, photoRequired: true, takePhoto: () async => blinked)
          as TapRejected;
    }

    test('every punch carries face.blink, false without a blink (card, button, plain photo)', () async {
      await service.handle('A', mode: PunchMode.auto);
      await service.handleButton(mode: PunchMode.auto);
      await service.handle('B', mode: PunchMode.auto, photoRequired: true, takePhoto: () async => photo);
      expect(sent.map((b) => b['face']), everyElement({'blink': false}));
      expect(sent.last['photo'], photo.toJson(), reason: 'blink is not inside photo');
    });

    test('a photo taken after a blink: face.blink true', () async {
      await service.handle('A', mode: PunchMode.auto, photoRequired: true, takePhoto: () async => blinked);
      expect(sent.single['face'], {'blink': true});
      expect(blinked.toJson(), photo.toJson(), reason: 'the photo object itself is unchanged');
    });

    test('an offline resend keeps face', () async {
      answer = (_) => const ApiUnreachable('timeout');
      await service.handle('A', mode: PunchMode.auto, photoRequired: true, takePhoto: () async => blinked);
      answer = (_) => const ApiOk(PunchResult(result: 'check_in', message: 'ok'));
      await queue.flush();
      expect(sent.last['face'], {'blink': true});
      expect(sent.last['offline'], isTrue);
    });

    test('face_mismatch → Rejected with tries_left and the tap id', () async {
      final outcome = await refusedTap();
      expect(outcome.code, 'face_mismatch');
      expect(outcome.triesLeft, 1);
      expect(outcome.clientUuid, 'uuid-$uuidSeq');
      expect(outcome.canRetryFace, isTrue);
    });

    test('Try again: the same tap (client_uuid, time, place, card) with the new photo; one History row', () async {
      final first = await refusedTap();
      answer = (_) => const ApiOk(
        PunchResult(result: 'check_in', message: 'Checked in at 09:02 — Head Office', site: 'Head Office'),
      );
      now = now.add(const Duration(seconds: 30));
      final outcome = await service.retryFace(first.clientUuid!, takePhoto: () async => retake);
      expect(outcome, isA<TapSent>());
      expect((outcome as TapSent).photoTaken, isTrue);
      expect(sent, hasLength(2));
      for (final key in ['client_uuid', 'tapped_at', 'location', 'card_uid', 'action', 'device']) {
        expect(sent.last[key], sent.first[key], reason: key);
      }
      expect(sent.last['photo'], retake.toJson());
      expect(sent.last['face'], {'blink': true});
      expect(sent.last['offline'], isFalse);
      final rows = await store.recent();
      expect(rows, hasLength(1));
      expect(rows.single.status, TapStatus.sent);
    });

    test('refused again: tries_left 0; Cancel on the camera → nothing sent, still refused', () async {
      final first = await refusedTap();
      answer = (_) => mismatch(0);
      final second = await service.retryFace(first.clientUuid!, takePhoto: () async => retake) as TapRejected;
      expect((second.triesLeft, second.clientUuid), (0, first.clientUuid));
      expect(await service.retryFace(first.clientUuid!, takePhoto: () async => null), isA<TapCancelled>());
      expect(sent, hasLength(2));
      expect((await store.byUuid(first.clientUuid!))!.status, TapStatus.rejected);
    });

    test('the third failure is saved for HR review: Sent with faceReview and the server message', () async {
      final first = await refusedTap();
      answer = (_) => const ApiOk(
        PunchResult(
          result: 'check_in',
          message: "Checked in at 09:02 — Head Office\nYour face didn't match: sent to HR for review.",
          site: 'Head Office',
          faceReview: true,
        ),
      );
      final outcome = await service.retryFace(first.clientUuid!, takePhoto: () async => retake) as TapSent;
      expect(outcome.faceReview, isTrue);
      expect(outcome.message, contains('sent to HR for review'));
      expect((await store.byUuid(first.clientUuid!))!.faceReview, isTrue);
    });

    test('Try again is only for a face_mismatch refusal', () async {
      answer = (_) => const ApiRejected(status: 422, code: 'too_soon', message: 'Too soon');
      final rejected = await service.handle('A', mode: PunchMode.auto) as TapRejected;
      expect(rejected.canRetryFace, isFalse);
      expect(await service.retryFace(rejected.clientUuid!, takePhoto: () async => photo), isA<TapIgnored>());
      expect(sent, hasLength(1));
    });

    test('Try again on a button check-in stays a button check-in (no card_uid)', () async {
      answer = (_) => mismatch(1);
      final first =
          await service.handleButton(mode: PunchMode.auto, photoRequired: true, takePhoto: () async => blinked)
              as TapRejected;
      answer = (_) => const ApiOk(PunchResult(result: 'check_in', message: 'ok', site: 'Outside sites'));
      final outcome = await service.retryFace(first.clientUuid!, takePhoto: () async => retake) as TapSent;
      expect(outcome.byButton, isTrue);
      expect(sent.last.containsKey('card_uid'), isFalse);
    });

    test('other taps waiting by then: the retry is marked offline (never refused again) and shows Saved', () async {
      final first = await refusedTap();
      await store.insert(waitingTap(uuid: 'other'));
      answer = (_) => const ApiOk(PunchResult(result: 'check_in', message: 'ok'));
      final outcome = await service.retryFace(first.clientUuid!, takePhoto: () async => retake);
      expect(outcome, isA<TapSaved>());
      await queue.flush();
      expect(sent[1]['client_uuid'], first.clientUuid, reason: 'the retried tap keeps its place');
      expect(sent[1]['offline'], isTrue);
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/core/tap/tap_service_test.dart` → FAIL (`withBlink`, `retryFace`, `triesLeft`, `clientUuid`, `canRetryFace`, `faceReview` not defined).

- [ ] **Step 3: `PunchPhoto`.** In `lib/core/photo/punch_photo.dart`, replace the constructor and add the field and method:

```dart
  const PunchPhoto({
    required this.jpeg,
    required this.takenAt,
    required this.faces,
    this.mime = 'image/jpeg',
    this.blinked = false,
  });
```

After `final String mime;` add:

```dart

  /// Face check: the camera waited for a blink before taking this photo. Sent as `face.blink`
  /// next to `photo`, not inside it (face check §4.2).
  final bool blinked;

  PunchPhoto withBlink() => PunchPhoto(jpeg: jpeg, takenAt: takenAt, faces: faces, mime: mime, blinked: true);
```

(`toJson` is unchanged.)

- [ ] **Step 4: `buildPunchBody`.** In `lib/core/tap/punch_body.dart`, after `'photo': ?photo?.toJson(),` add:

```dart
    // Face check §4.2: on every punch, so the server can tell this app from one without face
    // check; `blink` only when the camera waited for a blink before the photo.
    'face': {'blink': photo?.blinked ?? false},
```

- [ ] **Step 5: `TapOutcome`.** In `lib/core/tap/tap_outcome.dart`:
  - `TapSent`: add `this.faceReview = false,` after `this.byButton = false,` in the constructor, and after `final bool byButton;` (in `TapSent`) add:
    ```dart

      /// Recorded, but the face did not match: saved for HR review (face check §3.4).
      final bool faceReview;
    ```
  - Replace the whole `TapRejected` class with:
    ```dart
    /// 4xx: refused; never retried.
    final class TapRejected extends TapOutcome {
      const TapRejected({required this.code, required this.message, this.clientUuid, this.triesLeft});

      final String code;
      final String message;

      /// The refused tap (face check **Try again** sends it again).
      final String? clientUuid;

      /// `face_mismatch`: refusals left before the next mismatch is saved for HR review.
      final int? triesLeft;

      bool get isUnauthorized => code == ErrorCodes.invalidToken || code == 'http_401';

      /// `face_mismatch` (face check §4.2): the camera may open again for the same tap.
      bool get canRetryFace => code == ErrorCodes.faceMismatch && clientUuid != null;
    }
    ```

- [ ] **Step 6: `TapService`.** In `lib/core/tap/tap_service.dart`, replace the end of `_record` — from

```dart
    await _queue.flush();

    final row = await _store.byUuid(clientUuid);
```

down to the closing `}` of the class — with:

```dart
    await _queue.flush();
    return _outcomeOf(clientUuid, readAt, photoTaken: photo != null, byButton: byButton);
  }

  /// Face check **Try again** (face check §4.2): the tap the server refused with `face_mismatch`
  /// is sent again — same `client_uuid`, time, place and device — with a new photo. The server
  /// did not keep its `client_uuid`, so it is not a replay. Taps waiting by then go first and
  /// the retry is marked offline (offline mismatches are saved for HR review, never refused).
  Future<TapOutcome> retryFace(String clientUuid, {required Future<PunchPhoto?> Function() takePhoto}) async {
    final row = await _store.byUuid(clientUuid);
    if (row == null || row.status != TapStatus.rejected || row.resultCode != ErrorCodes.faceMismatch) {
      return const TapIgnored();
    }
    final photo = await takePhoto();
    if (photo == null) return const TapCancelled();
    if (!_acceptsTaps()) return const TapNeedsLogin();
    final queuedBehind = await _store.waitingCount() > 0;
    await _store.requeue(
      clientUuid,
      request: {
        ...row.request,
        'offline': queuedBehind,
        'photo': photo.toJson(),
        'face': {'blink': photo.blinked},
      },
    );
    final readAt = row.tappedAt ?? row.createdAt;
    final byButton = !row.request.containsKey('card_uid');
    if (queuedBehind) {
      unawaited(_queue.flush());
      return TapSaved(tappedAt: readAt, photoTaken: true, byButton: byButton);
    }
    await _queue.flush();
    return _outcomeOf(clientUuid, readAt, photoTaken: true, byButton: byButton);
  }

  /// What the stored row of [clientUuid] says after its send (spec §6.2).
  Future<TapOutcome> _outcomeOf(
    String clientUuid,
    DateTime readAt, {
    required bool photoTaken,
    required bool byButton,
  }) async {
    final row = await _store.byUuid(clientUuid);
    return switch (row?.status) {
      TapStatus.sent => TapSent(
        result: row!.resultCode ?? '',
        message: row.resultMessage ?? '',
        site: row.resultSite,
        time: row.resultTime,
        tappedAt: readAt,
        photoTaken: photoTaken,
        byButton: byButton,
        faceReview: row.faceReview,
      ),
      TapStatus.rejected => TapRejected(
        code: row!.resultCode ?? '',
        message: row.resultMessage ?? '',
        clientUuid: clientUuid,
        triesLeft: row.triesLeft,
      ),
      _ when row?.lastError == ErrorCodes.accessSwitchedOff => TapSaved(
        tappedAt: readAt,
        photoTaken: photoTaken,
        heldBy: ErrorCodes.accessSwitchedOff,
        byButton: byButton,
      ),
      _ =>
        _queue.isPaused
            ? const TapNeedsLogin()
            : TapSaved(tappedAt: readAt, photoTaken: photoTaken, byButton: byButton),
    };
  }
}
```

- [ ] **Step 7: Run** `flutter test test/core/tap/tap_service_test.dart` → PASS (the existing tests are unchanged: they check single keys of the punch, never the whole body).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`; `flutter test test/core` → all pass.

---

### Task A9: The check-in camera waits for one blink

**Files:** Modify `lib/features/photo/photo_capture_screen.dart`. Test: `test/features/photo/photo_capture_screen_test.dart`.

- [ ] **Step 1: Failing tests.** In `test/features/photo/photo_capture_screen_test.dart`:
  - give `open(...)` a `bool waitForBlink = false,` parameter (after `bool canStream = true,`) and build the screen with `PhotoCaptureScreen(camera: camera, faceFinder: faces, encode: fakeEncode, waitForBlink: waitForBlink)`;
  - at the end of `main()` (after the existing tests, so `liveFrame` is in scope) add:

```dart
  group('face check: one blink takes the photo (face check §4.2)', () {
    final eyesOpen = scanOf([face(eyes: 0.95)]);
    final eyesClosed = scanOf([face(eyes: 0.05)]);

    testWidgets('no countdown, "Blink to take the photo"; the blink takes it, marked blinked', (tester) async {
      await open(tester, waitForBlink: true);
      expect(find.text('Blink to take the photo'), findsOneWidget);
      expect(find.byKey(const Key('photo.blink_wait')), findsOneWidget);
      expect(find.text('3'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(camera.captures, 0, reason: 'no timer takes the photo');
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      expect(camera.captures, 0);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(popped, isTrue);
      expect(result!.blinked, isTrue);
    });

    testWidgets('after the blink the photo waits for a good face', (tester) async {
      await open(tester, waitForBlink: true);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, scanOf([face(eyes: 0.95, yaw: 30)]));
      expect(camera.captures, 0);
      expect(find.text('Face the camera'), findsOneWidget);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(result!.blinked, isTrue);
    });

    testWidgets('a lost face (two frames) starts the blink over', (tester) async {
      await open(tester, waitForBlink: true);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, noFaceScan);
      await liveFrame(tester, noFaceScan);
      await liveFrame(tester, eyesOpen);
      expect(camera.captures, 0, reason: 'eyes open again, but the blink started over');
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(result!.blinked, isTrue);
    });

    testWidgets('no blink for 10 s: the shutter unlocks and takes the photo without one', (tester) async {
      await open(tester, waitForBlink: true);
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pump();
      expect(camera.captures, 0, reason: 'locked while waiting for a blink');
      await tester.pump(const Duration(seconds: 10));
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(result!.blinked, isFalse);
    });

    testWidgets('a camera without live frames counts down as before (no blink can be seen)', (tester) async {
      await open(tester, waitForBlink: true, canStream: false);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('One face in view'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(result!.blinked, isFalse);
    });

    testWidgets('a refused photo: Try again waits for a new blink, not a countdown', (tester) async {
      await open(tester, waitForBlink: true, scans: [noFaceScan, goodScan]);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pump();
      expect(find.text('No face found'), findsOneWidget);
      expect(camera.captures, 1);
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(find.text('Blink to take the photo'), findsOneWidget);
      expect(find.text('3'), findsNothing);
      await liveFrame(tester, eyesOpen);
      expect(camera.captures, 1, reason: 'the old blink does not count');
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(camera.captures, 2);
      expect(result!.blinked, isTrue);
    });

    testWidgets('Arabic: the blink hint fits', (tester) async {
      await open(tester, waitForBlink: true, locale: const Locale('ar'));
      expect(find.text('ارمش لالتقاط الصورة'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
    });

    testWidgets('without face check: the countdown as today, the photo not marked blinked', (tester) async {
      await open(tester);
      expect(find.text('3'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(result!.blinked, isFalse);
    });
  });
```

- [ ] **Step 2: Run** `flutter test test/features/photo/photo_capture_screen_test.dart` → FAIL (`waitForBlink` is not a parameter of `PhotoCaptureScreen`).

- [ ] **Step 3: Implement** in `lib/features/photo/photo_capture_screen.dart`:
  - Add `import '../../core/face/face_liveness.dart';` after `import '../../app/tokens.dart';`.
  - `enum _Phase { opening, countdown, checking, failed, unavailable }` → `enum _Phase { opening, countdown, blink, checking, failed, unavailable }`.
  - In the constructor, after `this.cardReadAt,` add:
    ```dart
        this.waitForBlink = false,
        this.blinkFallback = const Duration(seconds: 10),
    ```
  - After `final DateTime? cardReadAt;` add:
    ```dart

      /// Face check (face check §4.2): no countdown; the photo is taken once the person blinks
      /// with a good face in view. Without a blink for [blinkFallback] (glasses or glare can hide
      /// the eyes from the detector) the shutter unlocks and takes the photo without one, so
      /// nobody is stuck at the door; the server matches the face either way.
      final bool waitForBlink;
      final Duration blinkFallback;
    ```
  - In the state, after `bool _done = false;` add:
    ```dart
      final _blink = BlinkDetector();
      int _lostFrames = 0;
      Timer? _fallbackTimer;
      bool _shutterUnlocked = false;
    ```
  - In `dispose`, replace `    _frameCooldown?.cancel();` + newline + `    unawaited(widget.camera.close());` with:
    ```dart
        _frameCooldown?.cancel();
        _fallbackTimer?.cancel();
        unawaited(widget.camera.close());
    ```
  - In `didChangeAppLifecycleState`, replace `      _timer?.cancel();` + newline + `      _closedByPause = true;` with:
    ```dart
          _timer?.cancel();
          _fallbackTimer?.cancel();
          _closedByPause = true;
    ```
  - Replace the methods `_startCountdown` and `_startGuidance` with:
    ```dart
      void _startCountdown() {
        if (widget.waitForBlink) {
          unawaited(_waitForBlink());
          return;
        }
        _countDown();
        unawaited(_startGuidance());
      }

      /// The 3 s countdown with automatic capture.
      void _countDown() {
        _timer?.cancel();
        setState(() {
          _phase = _Phase.countdown;
          _remaining = widget.countdownSeconds;
          _message = null;
          _live = null;
        });
        _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
          if (_remaining <= 1) {
            timer.cancel();
            _capture();
          } else {
            setState(() => _remaining--);
          }
        });
      }

      /// Face check: live frames wait for a blink; the shutter unlocks after
      /// [PhotoCaptureScreen.blinkFallback]. A camera without live frames cannot see a blink: it
      /// counts down as without face check.
      Future<void> _waitForBlink() async {
        _timer?.cancel();
        _fallbackTimer?.cancel();
        _blink.reset();
        _lostFrames = 0;
        setState(() {
          _phase = _Phase.blink;
          _message = null;
          _live = null;
        });
        if (!_shutterUnlocked) {
          _fallbackTimer = Timer(widget.blinkFallback, () {
            if (mounted) setState(() => _shutterUnlocked = true);
          });
        }
        final streaming = await _startGuidance();
        if (!streaming && mounted && _phase == _Phase.blink) _countDown();
      }

      Future<bool> _startGuidance() async {
        try {
          return await widget.camera.startFrames(_onFrame);
        } catch (_) {
          // No live guidance on this phone; the photo is still checked.
          return false;
        }
      }
    ```
  - In `_onFrame`, replace `if (_frameBusy || _phase != _Phase.countdown || !mounted) return;` with
    ```dart
        if (_frameBusy || (_phase != _Phase.countdown && _phase != _Phase.blink) || !mounted) return;
    ```
  - Replace `_checkFrame` with:
    ```dart
      Future<void> _checkFrame(PreviewFrame frame) async {
        try {
          final scan = await widget.faceFinder.scanFrame(frame);
          final quality = scan.quality;
          if (mounted && _phase == _Phase.blink && _blinkSeen(scan, quality)) {
            unawaited(_capture(blinked: true));
          } else if (mounted && (_phase == _Phase.countdown || _phase == _Phase.blink) && quality != _live) {
            setState(() => _live = quality);
          }
        } catch (_) {
          // Guidance only: the photo check decides.
        } finally {
          _frameCooldown?.cancel();
          if (mounted) {
            if (widget.waitForBlink) {
              _frameBusy = false; // a blink lasts 100–400 ms: every frame the detector can take
            } else {
              _frameCooldown = Timer(_frameGap, () => _frameBusy = false);
            }
          }
        }
      }

      /// Face check: true once the person blinked and the face is good (the photo itself must
      /// still pass the photo rule). Losing the face for [lostFaceFrames] frames starts the blink
      /// over.
      bool _blinkSeen(FaceScan scan, FaceQuality quality) {
        if (quality == FaceQuality.noFace || quality == FaceQuality.tooManyFaces) {
          if (++_lostFrames >= lostFaceFrames) _blink.reset();
          return false;
        }
        _lostFrames = 0;
        _blink.add(mainFace(scan.faces)!);
        return _blink.blinked && quality == FaceQuality.ok;
      }
    ```
  - Replace the start of `_capture`
    ```dart
      Future<void> _capture() async {
        if (_phase == _Phase.checking || _done) return;
        _timer?.cancel();
    ```
    with
    ```dart
      /// [blinked]: taken because the person blinked (face check); sent as `face.blink`.
      Future<void> _capture({bool blinked = false}) async {
        if (_phase == _Phase.checking || _done) return;
        _timer?.cancel();
        _fallbackTimer?.cancel();
    ```
    and, further down in `_capture`,
    ```dart
          case PhotoAccepted(:final photo):
            _finish(photo);
          case PhotoRejected(:final problem):
            _fail(_problemText(problem));
    ```
    with
    ```dart
          case PhotoAccepted(:final photo):
            _finish(blinked ? photo.withBlink() : photo);
          case PhotoRejected(:final problem):
            _fail(photoProblemText(problem));
    ```
  - Delete the method `String _problemText(PhotoProblem problem) => switch (problem) { … };` and add it as a public top-level function at the end of the file (the registration camera uses it too):
    ```dart
    /// What to fix, for a photo or live-frame verdict.
    String photoProblemText(PhotoProblem problem) => switch (problem) {
      PhotoProblem.noFace => 'photo.no_face'.tr(),
      PhotoProblem.tooManyFaces => 'photo.many_faces'.tr(),
      PhotoProblem.notWhole => 'photo.whole_face'.tr(),
      PhotoProblem.tooFar => 'photo.move_closer'.tr(),
      PhotoProblem.notFacing => 'photo.face_camera'.tr(),
      PhotoProblem.checkFailed => 'photo.check_failed'.tr(),
    };
    ```
  - In `build`, replace
    ```dart
                              if (showPreview) _CoverPreview(child: widget.camera.preview()),
                              if (showPreview)
                                IgnorePointer(
                                  child: _FaceGuide(good: _phase == _Phase.countdown && _live == FaceQuality.ok),
                                ),
    ```
    with
    ```dart
                              if (showPreview) CameraCoverPreview(child: widget.camera.preview()),
                              if (showPreview)
                                IgnorePointer(
                                  child: FaceOval(
                                    good:
                                        (_phase == _Phase.countdown || _phase == _Phase.blink) &&
                                        _live == FaceQuality.ok,
                                  ),
                                ),
    ```
  - Replace `bool get _canShoot => _phase == _Phase.countdown || _phase == _Phase.failed;` with:
    ```dart
      /// Face check: the shutter stays locked while waiting for a blink, until
      /// [PhotoCaptureScreen.blinkFallback] has passed.
      bool get _canShoot => switch (_phase) {
        _Phase.countdown => true,
        _Phase.blink => _shutterUnlocked,
        _Phase.failed => !widget.waitForBlink || _shutterUnlocked,
        _ => false,
      };
    ```
  - Replace the doc comment and body of `_liveChip` with:
    ```dart
      /// Live chip: the instruction until a frame is checked, then what to fix, or "Hold still"
      /// once the face is good (face check: "Blink to take the photo").
      Widget _liveChip() {
        final live = _live;
        final blinking = _phase == _Phase.blink;
        if (live == null) {
          return Pill(
            text: blinking ? 'face.blink_hint'.tr() : 'photo.face_chip'.tr(),
            icon: blinking ? Icons.visibility_rounded : Icons.face_rounded,
            foreground: TapInColors.ink,
          );
        }
        final problem = PhotoProblem.of(live);
        if (problem == null) {
          return Pill(
            key: const Key('photo.live_ok'),
            text: blinking ? 'face.blink_hint'.tr() : 'photo.face_ok'.tr(),
            icon: Icons.check_circle_rounded,
            foreground: TapInColors.ink,
            iconColor: TapInColors.successStrong,
          );
        }
        return Pill(
          key: const Key('photo.live_hint'),
          text: photoProblemText(problem),
          icon: Icons.info_outline_rounded,
          foreground: TapInColors.ink,
          iconColor: TapInColors.warning,
          background: TapInColors.warningTint,
        );
      }
    ```
  - In `_bottomOfWell`, before `      case _Phase.checking:` add:
    ```dart
          case _Phase.blink:
            return Container(
              key: const Key('photo.blink_wait'),
              width: 72,
              height: 72,
              decoration: const BoxDecoration(color: TapInColors.surfaceRaised, shape: BoxShape.circle),
              alignment: Alignment.center,
              child: const Icon(Icons.visibility_rounded, size: 36, color: TapInColors.ink),
            );
    ```
  - Make the two helper widgets public for the registration camera. Rename `class _CoverPreview` → `class CameraCoverPreview` (constructor `const CameraCoverPreview({super.key, required this.child});`) and `class _FaceGuide` → `class FaceOval` (constructor `const FaceOval({super.key, required this.good});`). Keep their bodies and the inner `Key('photo.face_guide')`. Update the doc comment of `FaceOval` to "Oval outline where the face should be (220 × 290): white, green while the live check finds a good face. Shared with the face check registration camera."

- [ ] **Step 4: Run** `flutter test test/features/photo/photo_capture_screen_test.dart` → PASS (all existing tests unchanged, plus the 8 new ones).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A10: Home — registration required, Try again on a mismatch, blink camera when face check is on

**Files:** Modify `lib/features/home/home_controller.dart`, `lib/features/home/home_actions.dart`, `lib/features/home/home_screen.dart`, `test/features/home/home_view_test.dart` (`RecordingActions`). Test: create `test/features/home/face_check_test.dart`.

- [ ] **Step 1: Failing test.** Create `test/features/home/face_check_test.dart`:

```dart
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show ResponseBody;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/providers.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/location_tracker.dart';
import 'package:nfc_attendance/core/photo/punch_photo.dart';
import 'package:nfc_attendance/core/queue/sqlite_tap_store.dart';
import 'package:nfc_attendance/core/session/session.dart';
import 'package:nfc_attendance/core/tap/tap_outcome.dart';
import 'package:nfc_attendance/features/home/home_controller.dart';
import 'package:nfc_attendance/features/home/home_state.dart';

import '../../helpers/app_scope.dart';
import '../../helpers/queue_fixtures.dart';
import '../../helpers/site_fixtures.dart';
import '../../helpers/stub_adapter.dart';

const base = 'http://localhost:8046/nfc/api/v1';
const card = '04DB8FE23B1590';

const registered = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
  photoRequired: true,
  faceCheck: FaceCheck(isRequired: true, isRegistered: true),
);

const faceCheckOff = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
);

/// Face check at check-in (face check §4.2) through the real Home controller, tap service, queue
/// and session, with a GPS stream the test drives.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SqliteTapStore taps;
  late StubAdapter adapter;
  late StreamController<GpsFix> gps;
  late LocationTracker tracker;
  late ProviderContainer container;
  late List<ResponseBody Function()> punchAnswers;
  late ResponseBody Function() statusAnswer;

  ResponseBody status({required bool photo, Map<String, Object?>? face}) => jsonResponse(200, {
    'employee': {'id': 17, 'name': 'Ahmed Ali'},
    'state': 'checked_out',
    'settings': {'punch_mode': 'auto', 'photo_required': photo, 'face_check': ?face},
  });

  ResponseBody mismatch(int triesLeft) => jsonResponse(
    422,
    errorBody(
      'face_mismatch',
      "Your face doesn't match. Face the camera in good light and try again.",
      {'tries_left': triesLeft},
    ),
  );

  PunchPhoto photo(int n) =>
      PunchPhoto(jpeg: Uint8List.fromList([0xFF, 0xD8, n, 0xFF, 0xD9]), takenAt: DateTime.now(), faces: 1)
          .withBlink();

  HomeController home() => container.read(homeControllerProvider.notifier);
  HomeState state() => container.read(homeControllerProvider);
  Session session() => container.read(sessionProvider);
  List<Map<String, Object?>> punches() => [
    for (var i = 0; i < adapter.requests.length; i++)
      if (adapter.requests[i].uri.path.endsWith('/punch')) adapter.bodyOf(i),
  ];
  int statusCalls() => adapter.requests.where((r) => r.uri.path.endsWith('/status')).length;

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 50 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> start(Session initial) async {
    container = ProviderContainer(
      overrides: appOverrides(
        session: initial,
        taps: taps,
        adapter: adapter,
        store: memorySessionStore(),
        extra: [locationTrackerProvider.overrideWithValue(tracker)],
      ),
    );
    final sub = container.listen(homeControllerProvider, (_, _) {});
    tracker.start();
    gps.add(north(20, accuracy: 5, capturedAt: DateTime.now()));
    await pumpEventQueue();
    addTearDown(() async {
      await pumpEventQueue();
      sub.close();
      container.dispose();
    });
  }

  setUp(() async {
    taps = await openMemoryStore();
    punchAnswers = [];
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': true});
    adapter = StubAdapter((request) {
      final path = request.uri.path;
      if (path.endsWith('/punch')) return punchAnswers.removeAt(0)();
      if (path.endsWith('/status')) return statusAnswer();
      return jsonResponse(200, {'ok': true});
    });
    gps = StreamController<GpsFix>.broadcast();
    tracker = LocationTracker(openStream: () => gps.stream);
    addTearDown(() async {
      tracker.dispose();
      await gps.close();
      await taps.close();
    });
  });

  test('face_mismatch → Try again: the same tap with a new photo; the third failure goes to HR review', () async {
    await start(registered);
    punchAnswers = [
      () => mismatch(1),
      () => mismatch(0),
      () => jsonResponse(200, {
        'result': 'check_in',
        'message': "Checked in at 08:59 — Centrix Office\nYour face didn't match: sent to HR for review.",
        'site': 'Centrix Office',
        'time': '2026-11-29T05:59:00Z',
        'face_review': true,
      }),
    ];
    final first = await home().onCardRead(card, takePhoto: () async => photo(1));
    expect((first as TapRejected).triesLeft, 1);
    expect(first.canRetryFace, isTrue);
    expect(state().result, same(first));

    final second = await home().retryFace(takePhoto: () async => photo(2));
    expect((second as TapRejected).triesLeft, 0);
    expect(state().result, same(second));

    final third = await home().retryFace(takePhoto: () async => photo(3));
    expect((third as TapSent).faceReview, isTrue);
    expect(state().result, same(third));
    expect(state().processing, isFalse);

    final bodies = punches();
    expect(bodies, hasLength(3));
    expect(bodies.map((b) => b['client_uuid']).toSet(), hasLength(1), reason: 'the same tap each time');
    expect(bodies.map((b) => (b['photo']! as Map)['data']).toSet(), hasLength(3), reason: 'a new photo each time');
    expect(bodies.map((b) => b['face']), everyElement({'blink': true}));
    expect(await taps.recent(), hasLength(1), reason: 'one row in History');
  });

  test('Try again is only for a face mismatch', () async {
    await start(registered);
    punchAnswers = [() => jsonResponse(422, errorBody('too_soon', 'Too soon after your last tap.'))];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    expect(await home().retryFace(takePhoto: () async => photo(2)), isA<TapIgnored>());
    expect(punches(), hasLength(1));
  });

  test('Try again, then Cancel on the camera: back to Home, nothing sent', () async {
    await start(registered);
    punchAnswers = [() => mismatch(1)];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    expect(await home().retryFace(takePhoto: () async => null), isA<TapCancelled>());
    expect(state().result, isNull);
    expect(state().processing, isFalse);
    expect(punches(), hasLength(1));
  });

  test('face_registration_required → /status first → the session needs registration', () async {
    await start(registered);
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': false}); // HR reset the face
    punchAnswers = [() => jsonResponse(409, errorBody('face_registration_required', 'Register your face to check in.'))];
    final outcome = await home().onCardRead(card, takePhoto: () async => photo(1));
    expect((outcome as TapRejected).code, 'face_registration_required');
    await until(() => session().needsFaceRegistration);
    expect(statusCalls(), greaterThan(0));
    expect(session().needsFaceRegistration, isTrue, reason: 'the router now opens the registration flow');
  });

  test('face_registration_required and /status unreachable: registration all the same', () async {
    await start(registered);
    statusAnswer = () => jsonResponse(503, {});
    punchAnswers = [() => jsonResponse(409, errorBody('face_registration_required', 'Register your face to check in.'))];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    await until(() => session().needsFaceRegistration);
    expect(session().needsFaceRegistration, isTrue);
    expect(session().photoRequired, isTrue);
  });

  test('HR just switched face check on: photo_required → /status → registration', () async {
    await start(faceCheckOff);
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': false});
    punchAnswers = [() => jsonResponse(422, errorBody('photo_required', 'A photo is required.'))];
    final outcome = await home().onCardRead(card);
    expect((outcome as TapRejected).code, 'photo_required');
    await until(() => session().needsFaceRegistration);
    expect(session().needsFaceRegistration, isTrue);
    expect(state().photoRequired, isTrue);
  });

  test('face check off (or exempt): unchanged — no registration, face.blink false, no photo', () async {
    await start(faceCheckOff);
    statusAnswer = () => status(photo: false);
    punchAnswers = [
      () => jsonResponse(200, {
        'result': 'check_in',
        'message': 'Checked in at 08:59 — Centrix Office',
        'site': 'Centrix Office',
      }),
    ];
    final outcome = await home().onCardRead(card);
    expect((outcome as TapSent).faceReview, isFalse);
    final body = punches().single;
    expect(body['face'], {'blink': false});
    expect(body.containsKey('photo'), isFalse);
    await pumpEventQueue();
    expect(session().needsFaceRegistration, isFalse);
  });
}
```

- [ ] **Step 2: Run** `flutter test test/features/home/face_check_test.dart` → FAIL (`retryFace` is not defined on `HomeController`).

- [ ] **Step 3: `HomeController`.** In `lib/features/home/home_controller.dart`:
  - add `import '../../core/api/error_codes.dart';` after `import '../../core/api/attendance_api.dart';`;
  - replace the whole `refreshStatus` method with:
    ```dart
      /// True when `/status` answered and the session took its settings.
      Future<bool> refreshStatus() async {
        if (!state.loggedIn) return false;
        final outcome = await _api.status();
        if (!mounted) return false;
        switch (outcome) {
          case ApiOk(:final value):
            state = state.copyWith(
              statusKind: value.state == AttendanceState.checkedIn ? StatusKind.checkedIn : StatusKind.checkedOut,
              since: value.since,
              site: value.site,
            );
            await _session.applyStatus(value);
            return true;
          case ApiRejected(isUnauthorized: true):
            await _session.expire();
          case ApiRejected(isSwitchedOff: true):
            state = state.copyWith(statusKind: StatusKind.unavailable);
            await _session.switchOff();
          case ApiRejected() || ApiUnreachable():
            state = state.copyWith(statusKind: StatusKind.unavailable);
        }
        return false;
      }
    ```
  - after `onCheckInButton`, add:
    ```dart
      /// Result screen **Try again** after `face_mismatch` (face check §4.2): the camera opens
      /// again and the same tap is sent with the new photo.
      Future<TapOutcome> retryFace({required Future<PunchPhoto?> Function() takePhoto}) async {
        final shown = state.result;
        if (shown is! TapRejected || !shown.canRetryFace || state.processing) return const TapIgnored();
        state = state.copyWith(result: null, processing: true);
        final outcome = await _taps.retryFace(shown.clientUuid!, takePhoto: takePhoto);
        if (!mounted) return outcome;
        _show(outcome);
        return outcome;
      }
    ```
  - in `_show`, replace
    ```dart
          case TapRejected():
            state = state.copyWith(processing: false, result: outcome, selectedAction: null);
            // The company may have changed its settings since the last /status (e.g. HR
            // switched photos on: `photo_required`). Re-read them so the next tap follows them
            // instead of being refused the same way again.
            unawaited(refreshStatus());
    ```
    with
    ```dart
          case TapRejected(:final code):
            state = state.copyWith(processing: false, result: outcome, selectedAction: null);
            // The company may have changed its settings since the last /status (e.g. HR
            // switched photos or face check on: `photo_required`). Re-read them so the next tap
            // follows them instead of being refused the same way again.
            if (code == ErrorCodes.faceRegistrationRequired) {
              unawaited(_openFaceRegistration());
            } else {
              unawaited(refreshStatus());
            }
    ```
  - after `_show`, add:
    ```dart
      /// `face_registration_required` (face check §4.2): `/status` first, so the session learns that
      /// face check is on and the router opens the registration flow. Without an answer from
      /// `/status`, the punch answer is enough.
      Future<void> _openFaceRegistration() async {
        if (!await refreshStatus()) await _session.needFaceRegistration();
      }
    ```

- [ ] **Step 4: `HomeActions` and every implementer.** In `lib/features/home/home_actions.dart`, after `void checkIn(PunchAction? action);` add:

```dart

  /// Result screen **Try again** after `face_mismatch` (face check §4.2).
  void retryFace();
```

In `test/features/home/home_view_test.dart` (`RecordingActions`), after the `checkIn` override add:

```dart
  @override
  void retryFace() => calls.add('retryFace');
```

In `lib/features/home/home_screen.dart`:
  - replace the doc comment line `  /// the GPS stream keeps running while the photo is taken. [cardRead] false: the` + next line `  /// Check in button (no "Card read at" line).` with:
    ```dart
      /// the GPS stream keeps running while the photo is taken. [cardRead] false: the
      /// Check in button or face check Try again (no "Card read at" line). With face check on,
      /// the camera waits for a blink (face check §4.2).
    ```
  - in `_takePhoto`, replace
    ```dart
        if (!mounted) return null;
        return Navigator.of(context).push<PunchPhoto?>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => PhotoCaptureScreen(
              cardReadAt: cardRead ? DateTime.now() : null,
              camera: CameraPluginSession(),
              faceFinder: MlKitFaceFinder(),
              encode: compressPhotoInBackground,
    ```
    with
    ```dart
        if (!mounted) return null;
        final blink = ref.read(sessionProvider).faceCheck.isRequired;
        return Navigator.of(context).push<PunchPhoto?>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => PhotoCaptureScreen(
              cardReadAt: cardRead ? DateTime.now() : null,
              camera: CameraPluginSession(),
              faceFinder: MlKitFaceFinder(eyes: blink),
              encode: compressPhotoInBackground,
              waitForBlink: blink,
    ```
  - after the `checkIn` override add:
    ```dart
      @override
      void retryFace() => unawaited(_controller.retryFace(takePhoto: () => _takePhoto(cardRead: false)));
    ```

- [ ] **Step 5: Run** `flutter test test/features/home` → PASS (the new file plus `access_switched_off_test`, `check_in_button_test`, `photo_setting_refresh_test`, `home_view_test` unchanged).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A11: Result screen — Try again on a mismatch, last-try line, face review, update_app

**Files:** Modify `lib/features/result/result_overlay.dart`, `lib/features/home/home_view.dart`. Test: `test/features/home/home_view_test.dart`.

- [ ] **Step 1: Failing tests.** In `test/features/home/home_view_test.dart` add the imports `import 'package:nfc_attendance/app/tokens.dart';` and `import 'package:nfc_attendance/features/result/result_overlay.dart';`, and at the end of the `group('result (AppResult)', …)` (after `'no GPS: nothing recorded'`) add:

```dart
    testWidgets('face_mismatch: message, reason, Try again; stays until a button is pressed', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: "Your face doesn't match. Face the camera in good light and try again.",
            clientUuid: 'u1',
            triesLeft: 1,
          ),
        ),
      );
      expect(find.text('Not recorded'), findsOneWidget);
      expect(find.text("Your face doesn't match. Face the camera in good light and try again."), findsOneWidget);
      expect(find.text("Face doesn't match"), findsOneWidget);
      expect(find.text("If it doesn't match again, it will be saved and sent to HR for review."), findsNothing);
      expect(find.text('Closes by itself in 4 s'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.calls, isEmpty, reason: 'no automatic close');
      await tester.tap(find.byKey(const Key('result.retry')));
      await tester.tap(find.byKey(const Key('result.done')));
      expect(actions.calls, ['retryFace', 'dismiss']);
    });

    testWidgets('face_mismatch with no tries left: the next failure goes to HR', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: 'No face found in the photo. Face the camera and try again.',
            clientUuid: 'u1',
            triesLeft: 0,
          ),
        ),
      );
      expect(find.text('No face found in the photo. Face the camera and try again.'), findsOneWidget);
      expect(find.text("If it doesn't match again, it will be saved and sent to HR for review."), findsOneWidget);
      expect(find.byKey(const Key('result.retry')), findsOneWidget);
    });

    testWidgets('face review: recorded, warning look, the server message, "Photo sent to HR"', (tester) async {
      const message = "Checked in at 08:59 — Head Office\nYour face didn't match: sent to HR for review.";
      await pump(
        tester,
        state(
          result: TapSent(
            result: 'check_in',
            message: message,
            site: 'Head Office',
            time: at,
            photoTaken: true,
            faceReview: true,
          ),
        ),
      );
      final title = find.descendant(of: find.byType(ResultOverlay), matching: find.text('Checked in'));
      expect(tester.widget<Text>(title).style!.color, TapInColors.warning);
      expect(find.text(message), findsOneWidget);
      expect(find.text('Photo sent to HR for review'), findsOneWidget);
      expect(find.text('${hm(at)} · Head Office'), findsNothing, reason: 'the server message says it all');
      expect(find.byKey(const Key('result.retry')), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(actions.calls, ['dismiss'], reason: 'recorded: closes by itself as usual');
    });

    testWidgets('update_app (an app without face check): the plain server message', (tester) async {
      await pump(
        tester,
        state(result: const TapRejected(code: 'update_app', message: 'Update the TapIn360 app to check in.')),
      );
      expect(find.text('Update the TapIn360 app to check in.'), findsOneWidget);
      expect(find.byKey(const Key('result.retry')), findsNothing);
      expect(find.text('Closes by itself in 4 s'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('any other refusal: no Try again, closes by itself', (tester) async {
      await pump(tester, state(result: const TapRejected(code: 'too_soon', message: 'Too soon', clientUuid: 'u1')));
      expect(find.byKey(const Key('result.retry')), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(actions.calls, ['dismiss']);
    });

    testWidgets('face_mismatch in Arabic fits', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: 'وجهك غير مطابق. وجّه وجهك نحو الكاميرا في إضاءة جيدة وحاول مرة أخرى.',
            clientUuid: 'u1',
            triesLeft: 0,
          ),
        ),
        locale: const Locale('ar'),
      );
      expect(find.text('الوجه غير مطابق'), findsOneWidget);
      expect(
        find.text('إذا لم يتطابق الوجه مرة أخرى، فسيُحفظ التسجيل ويُرسل إلى الموارد البشرية للمراجعة.'),
        findsOneWidget,
      );
      expect(find.text('حاول مرة أخرى'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
```

- [ ] **Step 2: Run** `flutter test test/features/home/home_view_test.dart` → FAIL (no `result.retry` button; no face texts on the result screen; title not in warning colour).

- [ ] **Step 3: `ResultOverlay`.** In `lib/features/result/result_overlay.dart`:
  - add `import '../../core/api/error_codes.dart';` after `import '../../app/tokens.dart';`;
  - replace the constructor and fields
    ```dart
      const ResultOverlay({
        super.key,
        required this.outcome,
        required this.onClose,
        this.duration = const Duration(seconds: 4),
      });

      final TapOutcome outcome;
      final VoidCallback onClose;
      final Duration duration;
    ```
    with
    ```dart
      const ResultOverlay({
        super.key,
        required this.outcome,
        required this.onClose,
        this.onRetry,
        this.duration = const Duration(seconds: 4),
      });

      final TapOutcome outcome;
      final VoidCallback onClose;

      /// Face check `face_mismatch` (face check §4.2): **Try again** opens the camera for the same
      /// tap. The screen then stays until a button is pressed.
      final VoidCallback? onRetry;
      final Duration duration;
    ```
  - replace the whole `initState` method of `_ResultOverlayState` with:
    ```dart
      @override
      void initState() {
        super.initState();
        if (widget.onRetry == null) _timer = Timer(widget.duration, widget.onClose);
        final outcome = widget.outcome;
        if (outcome is TapSent && !outcome.faceReview) {
          HapticFeedback.mediumImpact();
        } else {
          HapticFeedback.vibrate();
        }
      }
    ```
  - replace
    ```dart
                    const SizedBox(height: 20),
                    FilledButton(
                      key: const Key('result.done'),
                      onPressed: widget.onClose,
                      child: Text('result.done'.tr()),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'result.closes'.tr(),
                      textAlign: TextAlign.center,
                      style: TapInText.bodySmall(arabic: arabic),
                    ),
    ```
    with
    ```dart
                    const SizedBox(height: 20),
                    if (widget.onRetry != null) ...[
                      FilledButton(
                        key: const Key('result.retry'),
                        onPressed: widget.onRetry,
                        child: Text('common.try_again'.tr()),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton(
                        key: const Key('result.done'),
                        onPressed: widget.onClose,
                        child: Text('result.done'.tr()),
                      ),
                    ] else ...[
                      FilledButton(
                        key: const Key('result.done'),
                        onPressed: widget.onClose,
                        child: Text('result.done'.tr()),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        'result.closes'.tr(),
                        textAlign: TextAlign.center,
                        style: TapInText.bodySmall(arabic: arabic),
                      ),
                    ],
    ```
  - in `_reasons`, after `'no_sites',` add `'face_mismatch',`;
  - replace the whole `case TapSent(…):` branch of `_lookOf` with:
    ```dart
        case TapSent(
          :final result,
          :final message,
          :final site,
          :final time,
          :final tappedAt,
          :final photoTaken,
          :final byButton,
          :final faceReview,
        ):
          final when = hm(time ?? tappedAt);
          final title = switch (result) {
            'check_in' => 'result.checked_in'.tr(),
            'check_out' => 'result.checked_out'.tr(),
            _ => 'result.recorded'.tr(),
          };
          final place = _Row(_RowKind.ok, byButton ? 'result.row_location'.tr() : 'result.row_in_range'.tr());
          if (faceReview) {
            // Face check §3.4: recorded, but saved for HR review; the server's message says so.
            return _Look(
              circle: TapInColors.warningTint,
              icon: Icons.report_problem_rounded,
              iconColor: TapInColors.warning,
              title: title,
              titleColor: TapInColors.warning,
              message: message.isNotEmpty ? message : when,
              rows: [place, _Row(_RowKind.wait, 'result.row_face_review'.tr())],
            );
          }
          return _Look(
            circle: TapInColors.success,
            icon: Icons.check_rounded,
            iconColor: TapInColors.ink,
            title: title,
            message: site != null
                ? 'result.time_site'.tr(namedArgs: {'time': when, 'site': site})
                : (message.isNotEmpty ? message : when),
            rows: [
              place,
              if (photoTaken) _Row(_RowKind.ok, 'result.row_photo'.tr()),
            ],
          );
    ```
  - replace the `case TapRejected(:final code, :final message):` branch with:
    ```dart
        case TapRejected(:final code, :final message, :final triesLeft):
          return _Look(
            circle: rejected.$1,
            icon: rejected.$2,
            iconColor: rejected.$3,
            title: 'result.rejected'.tr(),
            titleColor: TapInColors.danger,
            message: message.isNotEmpty ? message : 'result.rejected_code'.tr(namedArgs: {'code': code}),
            rows: [
              if (_reasons.contains(code)) _Row(_RowKind.bad, 'result.reason.$code'.tr()),
              // Face check §3.4: the next failure is saved and sent to HR for review.
              if (code == ErrorCodes.faceMismatch && triesLeft == 0) _Row(_RowKind.wait, 'face.last_try'.tr()),
            ],
          );
    ```

- [ ] **Step 4: `HomeView`.** In `lib/features/home/home_view.dart` add `import '../../core/tap/tap_outcome.dart';` after `import '../../app/tokens.dart';`, and replace

```dart
            child: ResultOverlay(key: ValueKey(result), outcome: result, onClose: actions.dismissResult),
```

with

```dart
            child: ResultOverlay(
              key: ValueKey(result),
              outcome: result,
              onClose: actions.dismissResult,
              onRetry: result is TapRejected && result.canRetryFace ? actions.retryFace : null,
            ),
```

- [ ] **Step 5: Run** `flutter test test/features/home/home_view_test.dart` → PASS (the existing result tests are unchanged: they get no `onRetry` and close after 4 s).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`; `flutter test test/features` → all pass.

---

### Task A12: Registration camera guide

**Files:** Create `lib/features/face/face_guide_camera.dart`. Test: create `test/features/face/face_guide_camera_test.dart`.

- [ ] **Step 1: Failing test.** Create `test/features/face/face_guide_camera_test.dart`:

```dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/photo/camera_session.dart';
import 'package:nfc_attendance/core/photo/face_finder.dart';
import 'package:nfc_attendance/core/photo/punch_photo.dart';
import 'package:nfc_attendance/features/face/face_guide_camera.dart';

import '../../helpers/face_fixtures.dart';
import '../../helpers/localized.dart';
import '../../helpers/photo_fakes.dart';

void main() {
  late FakeCamera camera;
  late FakeFaceFinder faces;
  List<PunchPhoto>? photos;
  late int cancels;

  Future<void> open(
    WidgetTester tester, {
    List<FaceScan>? scans,
    FakeCamera? withCamera,
    Locale locale = const Locale('en'),
  }) async {
    camera = withCamera ?? FakeCamera();
    faces = FakeFaceFinder(scans ?? [goodScan]);
    photos = null;
    cancels = 0;
    await pumpLocalized(
      tester,
      FaceGuideCamera(
        camera: camera,
        faceFinder: faces,
        encode: fakeEncode,
        onPhotos: (taken) => photos = taken,
        onCancel: () => cancels++,
      ),
      locale: locale,
      settle: false,
    );
    await tester.pump();
    await tester.pump();
  }

  /// One live frame the finder judges as [scan]; the pumps let the guide (and a photo it asks
  /// for) finish.
  Future<void> frame(WidgetTester tester, FaceScan scan) async {
    faces.frameScan = scan;
    camera.sendFrame();
    await tester.pump();
    await tester.pump();
  }

  FaceScan look({double eyes = 0.95, double yaw = 0}) => scanOf([face(eyes: eyes, yaw: yaw)]);
  String instruction(WidgetTester tester) => tester.widget<Text>(find.byKey(const Key('face.instruction'))).data!;

  testWidgets('look straight → photo 1 → blink → photo 2 → turn left → turn right, with progress', (tester) async {
    await open(tester);
    expect(camera.opens, 1);
    expect(camera.streaming, isTrue);
    expect(find.text('Register your face'), findsOneWidget);
    expect(instruction(tester), 'Look straight');
    expect(find.text('Step 1 of 4'), findsOneWidget);

    await frame(tester, look());
    expect(camera.captures, 0, reason: 'one good frame is not steady yet');
    await frame(tester, look());
    expect(camera.captures, 1);
    expect(instruction(tester), 'Blink');
    expect(find.text('Step 2 of 4'), findsOneWidget);
    expect(camera.streaming, isTrue, reason: 'frames run again after the photo');

    await frame(tester, look());
    await frame(tester, look(eyes: 0.05));
    expect(camera.captures, 1, reason: 'eyes still closed');
    await frame(tester, look());
    expect(camera.captures, 2);
    expect(instruction(tester), 'Turn your head left');
    expect(find.text('Step 3 of 4'), findsOneWidget);

    await frame(tester, look(yaw: 31));
    expect(find.byKey(const Key('face.hint')), findsNothing, reason: 'no "Face the camera" while turning');
    expect(instruction(tester), 'Turn your head right');
    expect(find.text('Step 4 of 4'), findsOneWidget);
    expect(photos, isNull);

    await frame(tester, look(yaw: -31));
    expect(photos, hasLength(2));
    expect(photos!.map((p) => p.jpeg), everyElement([0xFF, 0xD8, 9, 9, 0xFF, 0xD9]), reason: 'processed like check-in photos');
    expect(camera.streaming, isFalse);
    expect(camera.discarded, ['/tmp/shot1.jpg', '/tmp/shot2.jpg']);
  });

  testWidgets('looking straight: the chip says what to fix; no photo until the face is good', (tester) async {
    await open(tester);
    await frame(tester, farFaceScan);
    expect(find.text('Move closer'), findsOneWidget);
    await frame(tester, farFaceScan);
    expect(camera.captures, 0);
    await frame(tester, look());
    expect(find.byKey(const Key('face.hint')), findsNothing);
    await frame(tester, look());
    expect(camera.captures, 1);
  });

  testWidgets('a lost face (two frames) restarts the current step: the blink starts over', (tester) async {
    await open(tester);
    await frame(tester, look());
    await frame(tester, look());
    await frame(tester, look());
    await frame(tester, look(eyes: 0.05));
    await frame(tester, noFaceScan);
    await frame(tester, noFaceScan);
    expect(find.text('No face found'), findsOneWidget);
    expect(instruction(tester), 'Blink', reason: 'the same step again');
    await frame(tester, look());
    expect(camera.captures, 1, reason: 'eyes open again, but the blink started over');
    await frame(tester, look(eyes: 0.05));
    await frame(tester, look());
    expect(camera.captures, 2);
  });

  testWidgets('a photo that fails the photo rule: the reason, and the step starts again', (tester) async {
    await open(tester, scans: [farFaceScan, goodScan]);
    await frame(tester, look());
    await frame(tester, look());
    expect(camera.captures, 1);
    expect(find.text('Move closer'), findsOneWidget);
    expect(instruction(tester), 'Look straight');
    expect(camera.streaming, isTrue);
    await frame(tester, look());
    expect(camera.captures, 1, reason: 'steady again from zero');
    await frame(tester, look());
    expect(camera.captures, 2);
    expect(instruction(tester), 'Blink');
  });

  testWidgets('Cancel → onCancel', (tester) async {
    await open(tester);
    await tester.tap(find.text('Cancel'));
    expect(cancels, 1);
  });

  testWidgets('a camera without live frames: no guide, says why', (tester) async {
    await open(tester, withCamera: FakeCamera()..canStream = false);
    expect(find.text("This phone's camera can't run the face check. Ask HR about face check."), findsOneWidget);
    expect(camera.captures, 0);
  });

  testWidgets('camera permission refused: explained', (tester) async {
    await open(
      tester,
      withCamera: FakeCamera(openError: const CameraUnavailable(CameraProblem.permissionDenied, 'denied')),
    );
    expect(find.text('Camera access is needed for the attendance photo. Allow it in Settings.'), findsOneWidget);
  });

  testWidgets('Arabic, right-to-left: instruction and progress fit', (tester) async {
    await open(tester, locale: const Locale('ar'));
    expect(Directionality.of(tester.element(find.byType(FaceGuideCamera))), TextDirection.rtl);
    expect(instruction(tester), 'انظر إلى الكاميرا مباشرة');
    expect(find.text('الخطوة 1 من 4'), findsOneWidget);
    await frame(tester, look());
    await frame(tester, look());
    expect(instruction(tester), 'ارمش بعينيك');
    expect(tester.takeException(), isNull);
  });
}
```

- [ ] **Step 2: Run** `flutter test test/features/face/face_guide_camera_test.dart` → FAIL (`face_guide_camera.dart` does not exist).

- [ ] **Step 3: Create `lib/features/face/face_guide_camera.dart`:**

```dart
import 'dart:async';
import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import '../../core/face/face_liveness.dart';
import '../../core/photo/camera_session.dart';
import '../../core/photo/face_finder.dart';
import '../../core/photo/photo_processor.dart';
import '../../core/photo/punch_photo.dart';
import '../common/tapin_widgets.dart';
import '../photo/photo_capture_screen.dart' show CameraCoverPreview, FaceOval, photoProblemText;

enum _Phase { opening, guiding, capturing, unavailable }

/// Registration camera of face check (face check §4.1): "Look straight" → photo 1 → "Blink" →
/// photo 2 → "Turn your head left" → "Turn your head right", driven by [RegistrationGuide] over
/// the live preview frames, with "Step n of 4". Each photo goes through the same processing and
/// photo rule as a check-in photo (640 px JPEG). [onPhotos] gets the two photos once every step
/// passed; Cancel or Back calls [onCancel].
class FaceGuideCamera extends StatefulWidget {
  const FaceGuideCamera({
    super.key,
    required this.camera,
    required this.faceFinder,
    required this.encode,
    required this.onPhotos,
    required this.onCancel,
    this.onOpenSettings,
  });

  final CameraSession camera;

  /// Must report the eye-open probabilities (`MlKitFaceFinder(eyes: true)`).
  final FaceFinder faceFinder;
  final Future<Uint8List> Function(Uint8List jpeg) encode;
  final void Function(List<PunchPhoto> photos) onPhotos;
  final VoidCallback onCancel;

  /// Opens the app's system settings (camera permission refused).
  final VoidCallback? onOpenSettings;

  @override
  State<FaceGuideCamera> createState() => _FaceGuideCameraState();
}

class _FaceGuideCameraState extends State<FaceGuideCamera> with WidgetsBindingObserver {
  late final _processor = PhotoProcessor(faces: widget.faceFinder, encode: widget.encode);
  final _guide = RegistrationGuide();
  final _photos = <PunchPhoto>[];
  _Phase _phase = _Phase.opening;
  CameraProblem? _cameraProblem;

  /// The camera opened but streams no live frames: no live-face check is possible.
  bool _noFrames = false;

  /// What to fix (live verdict, lost face or refused photo); null: the instruction says it all.
  String? _hint;
  bool _faceGood = false;
  bool _frameBusy = false;
  bool _closedByPause = false;
  bool _finished = false;

  bool get _turning => _guide.step == GuideStep.turnLeft || _guide.step == GuideStep.turnRight;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _open();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(widget.camera.close());
    unawaited(widget.faceFinder.close());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !_closedByPause) {
      _closedByPause = true;
      unawaited(widget.camera.close());
    } else if (state == AppLifecycleState.resumed && _closedByPause) {
      _closedByPause = false;
      _open();
    }
  }

  Future<void> _open() async {
    setState(() => _phase = _Phase.opening);
    try {
      await widget.camera.open();
    } on CameraUnavailable catch (e) {
      if (mounted) {
        setState(() {
          _phase = _Phase.unavailable;
          _cameraProblem = e.problem;
        });
      }
      return;
    }
    if (mounted) await _streamFrames();
  }

  /// Live frames drive the guide; the steps already passed (and their photos) are kept.
  Future<void> _streamFrames() async {
    setState(() => _phase = _Phase.guiding);
    var streaming = false;
    try {
      streaming = await widget.camera.startFrames(_onFrame);
    } catch (_) {
      // Treated as a camera without frames.
    }
    if (!streaming && mounted) {
      setState(() {
        _phase = _Phase.unavailable;
        _noFrames = true;
      });
    }
  }

  void _onFrame(PreviewFrame frame) {
    if (_frameBusy || _phase != _Phase.guiding || _finished || !mounted) return;
    _frameBusy = true;
    unawaited(_checkFrame(frame));
  }

  /// Every frame the detector can take: a blink lasts 100–400 ms.
  Future<void> _checkFrame(PreviewFrame frame) async {
    try {
      final scan = await widget.faceFinder.scanFrame(frame);
      if (!mounted || _phase != _Phase.guiding) return;
      final event = _guide.onFrame(scan.faces, scan.imageSize);
      final problem = PhotoProblem.of(scan.quality);
      setState(() {
        _faceGood = problem == null;
        // Turning the head is the point of the last two steps: no "Face the camera" there.
        _hint = event == GuideEvent.restarted
            ? 'photo.no_face'.tr()
            : (problem == null || _turning ? null : photoProblemText(problem));
      });
      if (event == GuideEvent.capture) {
        unawaited(_capture());
      } else if (_guide.step == GuideStep.done) {
        unawaited(_finish());
      }
    } catch (_) {
      // A frame the detector could not read: the next one counts.
    } finally {
      _frameBusy = false;
    }
  }

  Future<void> _capture() async {
    setState(() => _phase = _Phase.capturing);
    await _stopFrames();
    PhotoResult result;
    try {
      final shot = await widget.camera.capture();
      result = await _processor.process(shot);
      unawaited(widget.camera.discard(shot));
    } catch (_) {
      result = const PhotoRejected(PhotoProblem.checkFailed);
    }
    if (!mounted) return;
    switch (result) {
      case PhotoAccepted(:final photo):
        _photos.add(photo);
        _guide.photoTaken();
        _hint = null;
      case PhotoRejected(:final problem):
        _guide.photoRefused();
        _hint = photoProblemText(problem);
    }
    await _streamFrames();
  }

  Future<void> _finish() async {
    if (_finished) return;
    _finished = true;
    await _stopFrames();
    if (mounted) widget.onPhotos(List.unmodifiable(_photos));
  }

  Future<void> _stopFrames() async {
    try {
      await widget.camera.stopFrames();
    } catch (_) {
      // Nothing streaming.
    }
  }

  String _instruction() => switch (_guide.step) {
    GuideStep.lookStraight => 'face.look_straight'.tr(),
    GuideStep.blink => 'face.blink'.tr(),
    GuideStep.turnLeft => 'face.turn_left'.tr(),
    GuideStep.turnRight || GuideStep.done => 'face.turn_right'.tr(),
  };

  @override
  Widget build(BuildContext context) {
    final arabic = isArabic(context);
    final white = TapInText.body(arabic: arabic).copyWith(color: TapInColors.surfaceRaised);
    final showPreview = _phase == _Phase.guiding || _phase == _Phase.capturing;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onCancel();
      },
      child: Scaffold(
        backgroundColor: TapInColors.ink,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(TapInSpace.gutter, 20, TapInSpace.gutter, 24),
            child: Column(
              children: [
                Text('face.title'.tr(), textAlign: TextAlign.center, style: white.copyWith(fontSize: 15)),
                const SizedBox(height: TapInSpace.s1),
                Text(
                  _instruction(),
                  key: const Key('face.instruction'),
                  textAlign: TextAlign.center,
                  style: TapInText.heading(arabic: arabic).copyWith(color: TapInColors.surfaceRaised),
                ),
                const SizedBox(height: TapInSpace.s4),
                _StepProgress(step: _guide.stepNumber),
                const SizedBox(height: TapInSpace.s4),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(TapInRadius.lg),
                    child: ColoredBox(
                      color: TapInColors.cameraWell,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (showPreview) CameraCoverPreview(child: widget.camera.preview()),
                          if (showPreview) IgnorePointer(child: FaceOval(good: _faceGood && !_turning)),
                          if (showPreview)
                            Positioned(
                              top: 16,
                              left: 16,
                              right: 16,
                              child: Center(child: Semantics(liveRegion: true, child: _chip())),
                            ),
                          if (!showPreview) Center(child: _centerOfWell()),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: TapInColors.surfaceRaised,
                      textStyle: const TextStyle(fontSize: 16),
                    ),
                    onPressed: widget.onCancel,
                    child: Text('common.cancel'.tr()),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _chip() {
    if (_phase == _Phase.capturing) {
      return Pill(text: 'photo.checking'.tr(), icon: Icons.hourglass_top_rounded, foreground: TapInColors.ink);
    }
    final hint = _hint;
    if (hint == null) return const SizedBox.shrink();
    return Pill(
      key: const Key('face.hint'),
      text: hint,
      icon: Icons.info_outline_rounded,
      foreground: TapInColors.ink,
      iconColor: TapInColors.warning,
      background: TapInColors.warningTint,
    );
  }

  Widget _centerOfWell() {
    if (_phase == _Phase.opening) return const CircularProgressIndicator(color: TapInColors.surfaceRaised);
    if (_noFrames) return _wellMessage('face.no_live_camera'.tr());
    final (message, button, action) = switch (_cameraProblem) {
      CameraProblem.permissionDenied => (
        'photo.camera_denied'.tr(),
        widget.onOpenSettings == null ? null : 'banner.open_settings'.tr(),
        widget.onOpenSettings,
      ),
      CameraProblem.noFrontCamera => ('photo.no_camera'.tr(), null, null),
      _ => ('photo.camera_failed'.tr(), 'photo.try_again'.tr(), _open),
    };
    return _wellMessage(message, button: button, action: action);
  }

  Widget _wellMessage(String message, {String? button, VoidCallback? action}) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TapInText.body(arabic: isArabic(context)).copyWith(color: TapInColors.surfaceRaised),
          ),
          if (button != null) ...[
            const SizedBox(height: TapInSpace.s4),
            FilledButton(onPressed: action, child: Text(button)),
          ],
        ],
      ),
    );
  }
}

/// "Step 2 of 4" with one bar per step: passed steps green, the current one white.
class _StepProgress extends StatelessWidget {
  const _StepProgress({required this.step});

  final int step;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          children: [
            for (var i = 1; i <= RegistrationGuide.stepCount; i++) ...[
              if (i > 1) const SizedBox(width: 6),
              Expanded(
                child: Container(
                  height: 4,
                  decoration: BoxDecoration(
                    color: i < step
                        ? TapInColors.success
                        : (i == step ? TapInColors.surfaceRaised : TapInColors.borderStrong),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'face.step'.tr(namedArgs: {'n': '$step', 'total': '${RegistrationGuide.stepCount}'}),
          style: TapInText.tabular(
            TapInText.bodySmall(arabic: isArabic(context)).copyWith(color: TapInColors.surfaceRaised),
          ),
        ),
      ],
    );
  }
}
```

- [ ] **Step 4: Run** `flutter test test/features/face/face_guide_camera_test.dart` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A13: Registration flow screen (consent, guide, send, result)

**Files:** Create `lib/features/face/face_registration_screen.dart`. Test: create `test/features/face/face_registration_screen_test.dart`.

- [ ] **Step 1: Failing test.** Create `test/features/face/face_registration_screen_test.dart`:

```dart
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show DioException, RequestOptions, ResponseBody;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/providers.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/photo/face_finder.dart';
import 'package:nfc_attendance/core/queue/sqlite_tap_store.dart';
import 'package:nfc_attendance/core/session/session.dart';
import 'package:nfc_attendance/features/face/face_registration_screen.dart';

import '../../helpers/app_scope.dart';
import '../../helpers/face_fixtures.dart';
import '../../helpers/localized.dart';
import '../../helpers/photo_fakes.dart';
import '../../helpers/queue_fixtures.dart';
import '../../helpers/stub_adapter.dart';

const base = 'http://localhost:8046/nfc/api/v1';

const needsFace = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
  photoRequired: true,
  faceCheck: FaceCheck(isRequired: true),
);

Map<String, Object?> statusBody({required bool registered}) => {
  'employee': {'id': 17, 'name': 'Ahmed Ali'},
  'state': 'checked_out',
  'settings': {
    'punch_mode': 'auto',
    'photo_required': true,
    'face_check': {'required': true, 'registered': registered},
  },
};

void main() {
  late SqliteTapStore taps;
  late StubAdapter adapter;
  late ProviderContainer container;
  late List<FakeCamera> cameras;
  late FakeFaceFinder faces;
  late int done;
  late ResponseBody Function() registerAnswer;

  setUpAll(() async => taps = await openMemoryStore());
  tearDownAll(() => taps.close());
  setUp(() {
    cameras = [];
    done = 0;
    registerAnswer = () => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
    adapter = StubAdapter((request) {
      final path = request.uri.path;
      if (path.endsWith('/face/register')) return registerAnswer();
      if (path.endsWith('/status')) return jsonResponse(200, statusBody(registered: true));
      return jsonResponse(200, {'ok': true});
    });
  });

  FakeCamera camera() => cameras.last;

  Future<void> pump(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
    bool canStream = true,
    Future<String?> Function()? localIp,
  }) async {
    await pumpLocalized(
      tester,
      ProviderScope(
        overrides: appOverrides(session: needsFace, taps: taps, adapter: adapter, store: memorySessionStore()),
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            return FaceRegistrationScreen(
              onDone: () => done++,
              newCamera: () {
                final camera = FakeCamera()..canStream = canStream;
                cameras.add(camera);
                return camera;
              },
              newFaceFinder: () => faces = FakeFaceFinder([goodScan]),
              encode: fakeEncode,
              localIp: localIp ?? () async => '192.168.1.25',
            );
          },
        ),
      ),
      locale: locale,
    );
  }

  Future<void> agree(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('face.agree')));
    await tester.pump();
    await tester.pump();
    await tester.pump();
  }

  Future<void> frame(WidgetTester tester, FaceScan scan) async {
    faces.frameScan = scan;
    camera().sendFrame();
    await tester.pump();
    await tester.pump();
  }

  FaceScan look({double eyes = 0.95, double yaw = 0}) => scanOf([face(eyes: eyes, yaw: yaw)]);

  /// Every step of the guide passes; the photos are then being sent.
  Future<void> passGuide(WidgetTester tester) async {
    for (final scan in [look(), look(), look(), look(eyes: 0.05), look(), look(yaw: 31), look(yaw: -31)]) {
      await frame(tester, scan);
    }
  }

  List<Map<String, Object?>> registrations() => [
    for (var i = 0; i < adapter.requests.length; i++)
      if (adapter.requests[i].uri.path.endsWith('/face/register')) adapter.bodyOf(i),
  ];

  testWidgets('consent: what is stored and where; Agree / Not now; no camera yet', (tester) async {
    await pump(tester);
    expect(find.text('Face check'), findsOneWidget);
    expect(
      find.text(
        "Your company uses face check. TapIn360 stores a face template on your company's TapIn360 server, "
        'only for attendance. HR can delete it; it is deleted when you leave.',
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(find.byKey(const Key('face.not_now')), findsOneWidget);
    expect(cameras, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Not now: logged out; Login will say "Ask HR about face check."', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('face.not_now')));
    await settle(tester);
    final session = container.read(sessionProvider);
    expect((session.isLoggedIn, session.faceDeclined), (false, true));
    expect(adapter.requests.map((r) => r.uri.path), contains(endsWith('/logout')));
    expect(cameras, isEmpty);
  });

  testWidgets('Agree → guide → both photos sent with consent → "Face registered" → Continue', (tester) async {
    final ip = Completer<String?>(); // holds the send, so "Registering your face…" can be seen
    await pump(tester, localIp: () => ip.future);
    await agree(tester);
    expect(cameras, hasLength(1));
    expect(find.text('Look straight'), findsOneWidget);
    await passGuide(tester);
    expect(find.text('Registering your face…'), findsOneWidget);
    ip.complete('192.168.1.25');
    await settle(tester);

    final body = registrations().single;
    final jpeg = base64Encode([0xFF, 0xD8, 9, 9, 0xFF, 0xD9]);
    expect(body['photos'], [jpeg, jpeg]);
    expect(body['consent'], isTrue);
    expect(body['device'], {'hardware_id': 'hw-test-1', 'local_ip': '192.168.1.25'});
    expect(body, contains('app_version'));
    expect(find.text('Face registered'), findsOneWidget);
    expect(find.text('You can now check in.'), findsOneWidget);
    expect(container.read(sessionProvider).needsFaceRegistration, isFalse);
    expect(done, 0, reason: 'the success screen stays until Continue');
    await tester.tap(find.byKey(const Key('face.continue')));
    expect(done, 1);
  });

  const photoRefusals = <(int, String, String)>[
    (422, 'no_face', 'No face found. Look straight at the camera and try again.'),
    (422, 'two_faces', 'More than one face in the picture. Make sure you are alone and try again.'),
    (422, 'face_photos_differ', 'The two photos do not show the same face. Try again.'),
    (422, 'invalid_photo', 'The photo could not be read.'),
    (422, 'consent_required', 'Consent is required.'),
  ];
  for (final (status, code, message) in photoRefusals) {
    testWidgets('$code: the server message with Try again, which starts a new guide', (tester) async {
      registerAnswer = () => jsonResponse(status, errorBody(code, message));
      await pump(tester);
      await agree(tester);
      await passGuide(tester);
      await settle(tester);
      expect(find.text(message), findsOneWidget);
      expect(container.read(sessionProvider).needsFaceRegistration, isTrue);
      await tester.tap(find.byKey(const Key('face.try_again')));
      await tester.pump();
      await tester.pump();
      expect(cameras, hasLength(2), reason: 'a fresh camera for the new guide');
      expect(find.text('Look straight'), findsOneWidget);
      expect(find.text('Step 1 of 4'), findsOneWidget);
    });
  }

  testWidgets('no connection: the message; Try again sends the same photos (no new guide)', (tester) async {
    registerAnswer = () => throw DioException.connectionError(requestOptions: RequestOptions(), reason: 'down');
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.text("Can't reach the server. Check your internet connection and try again."), findsOneWidget);
    registerAnswer = () => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
    await tester.tap(find.byKey(const Key('face.try_again')));
    await settle(tester);
    expect(find.text('Face registered'), findsOneWidget);
    expect(cameras, hasLength(1));
    final sent = registrations();
    expect(sent, hasLength(2));
    expect(sent.last['photos'], sent.first['photos']);
  });

  testWidgets('phone not approved (403): the message; Try again sends the same photos', (tester) async {
    registerAnswer = () => jsonResponse(403, errorBody('device_not_allowed', 'This phone is not approved for you.'));
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.text('This phone is not approved for you.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('face.try_again')));
    await settle(tester);
    expect(cameras, hasLength(1));
    expect(registrations(), hasLength(2));
  });

  for (final code in ['already_registered', 'face_check_off']) {
    testWidgets('$code: Try again reads /status; no registration needed any more → on to Home', (tester) async {
      registerAnswer = () => jsonResponse(409, errorBody(code, 'msg $code'));
      await pump(tester);
      await agree(tester);
      await passGuide(tester);
      await settle(tester);
      expect(find.text('msg $code'), findsOneWidget);
      await tester.tap(find.byKey(const Key('face.try_again')));
      await settle(tester);
      expect(adapter.requests.where((r) => r.uri.path.endsWith('/status')), isNotEmpty);
      expect(done, 1);
    });
  }

  testWidgets('Cancel on the camera: back to the consent screen, camera closed', (tester) async {
    await pump(tester);
    await agree(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(camera().closes, greaterThanOrEqualTo(1));
  });

  testWidgets('Arabic: consent, guide and success fit at 390 × 844', (tester) async {
    await pump(tester, locale: const Locale('ar'));
    expect(find.text('التحقق من الوجه'), findsOneWidget);
    expect(find.text('موافق'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await agree(tester);
    expect(find.text('انظر إلى الكاميرا مباشرة'), findsOneWidget);
    await passGuide(tester);
    await settle(tester);
    expect(find.text('تم تسجيل الوجه'), findsOneWidget);
    expect(find.text('متابعة'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
```

- [ ] **Step 2: Run** `flutter test test/features/face/face_registration_screen_test.dart` → FAIL (`face_registration_screen.dart` does not exist).

- [ ] **Step 3: Create `lib/features/face/face_registration_screen.dart`:**

```dart
import 'dart:async';
import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/tokens.dart';
import '../../core/api/api_outcome.dart';
import '../../core/api/error_codes.dart';
import '../../core/device/local_ip.dart';
import '../../core/photo/camera_plugin_session.dart';
import '../../core/photo/camera_session.dart';
import '../../core/photo/face_finder.dart';
import '../../core/photo/mlkit_face_finder.dart';
import '../../core/photo/photo_compressor.dart';
import '../common/tapin_widgets.dart';
import 'face_guide_camera.dart';

enum _Step { consent, camera, sending, registered, refused }

/// What **Try again** does after a refusal.
enum _Retry {
  /// A photo problem (`no_face`, `two_faces`, `face_photos_differ`, …): a new guide.
  guide,

  /// No answer, or the phone or the seat was refused: the same photos again.
  resend,

  /// `already_registered` / `face_check_off`: the session is out of date; `/status` brings it up
  /// to date, and the flow ends when no registration is needed any more.
  status,
}

FaceFinder _faceFinderWithEyes() => MlKitFaceFinder(eyes: true);

/// Face check registration (face check §4.1), shown by the router while face check is on and the
/// employee has no face registered: consent → camera guide → `POST /face/register` → "Face
/// registered". **Not now** logs out (Login then says "Ask HR about face check."). Every refusal
/// is shown with **Try again**.
class FaceRegistrationScreen extends ConsumerStatefulWidget {
  const FaceRegistrationScreen({
    super.key,
    required this.onDone,
    this.newCamera = CameraPluginSession.new,
    this.newFaceFinder = _faceFinderWithEyes,
    this.encode = compressPhotoInBackground,
    this.localIp = localIpv4,
  });

  /// "Face registered" → **Continue**, or the server says none is needed: on to Home.
  final VoidCallback onDone;

  /// A fresh camera and face finder for each guide (the guide closes them when it ends).
  final CameraSession Function() newCamera;
  final FaceFinder Function() newFaceFinder;
  final Future<Uint8List> Function(Uint8List jpeg) encode;

  /// The phone's IPv4 now (`device.local_ip`, as for punches).
  final Future<String?> Function() localIp;

  @override
  ConsumerState<FaceRegistrationScreen> createState() => _FaceRegistrationScreenState();
}

class _FaceRegistrationScreenState extends ConsumerState<FaceRegistrationScreen> {
  _Step _step = _Step.consent;
  CameraSession? _camera;
  FaceFinder? _faceFinder;
  List<Uint8List> _photos = const [];
  String _message = '';
  _Retry _retry = _Retry.guide;

  /// The spinner is for `/status`, not for the photos ("Registering your face…" hidden).
  bool _checking = false;

  void _startGuide() {
    setState(() {
      _camera = widget.newCamera();
      _faceFinder = widget.newFaceFinder();
      _step = _Step.camera;
    });
  }

  Future<void> _decline() => ref.read(sessionProvider.notifier).declineFaceCheck();

  Future<void> _register(List<Uint8List> photos) async {
    setState(() {
      _photos = photos;
      _step = _Step.sending;
      _checking = false;
    });
    final localIp = await widget.localIp();
    final outcome = await ref.read(sessionProvider.notifier).registerFace(photos, localIp: localIp);
    if (!mounted) return;
    setState(() {
      switch (outcome) {
        case ApiOk():
          _step = _Step.registered;
        case ApiRejected(:final code, :final message):
          _refused(
            message.isNotEmpty ? message : 'face.failed'.tr(namedArgs: {'code': code}),
            switch (code) {
              ErrorCodes.alreadyRegistered || ErrorCodes.faceCheckOff => _Retry.status,
              ErrorCodes.deviceNotAllowed || ErrorCodes.accessSwitchedOff => _Retry.resend,
              _ => _Retry.guide,
            },
          );
        case ApiUnreachable():
          _refused('login.unreachable'.tr(), _Retry.resend);
      }
    });
  }

  void _refused(String message, _Retry retry) {
    _step = _Step.refused;
    _message = message;
    _retry = retry;
  }

  Future<void> _tryAgain() async {
    switch (_retry) {
      case _Retry.guide:
        _startGuide();
      case _Retry.resend:
        await _register(_photos);
      case _Retry.status:
        await _recheck();
    }
  }

  Future<void> _recheck() async {
    setState(() {
      _step = _Step.sending;
      _checking = true;
    });
    final session = ref.read(sessionProvider.notifier);
    final outcome = await ref.read(apiProvider).status();
    switch (outcome) {
      case ApiOk(:final value):
        await session.applyStatus(value);
      case ApiRejected(isUnauthorized: true):
        await session.expire();
      case ApiRejected() || ApiUnreachable():
        break;
    }
    if (!mounted || !ref.read(sessionProvider).isLoggedIn) return;
    if (ref.read(sessionProvider).needsFaceRegistration) {
      setState(() => _step = _Step.refused);
    } else {
      widget.onDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_step == _Step.camera) {
      return FaceGuideCamera(
        key: ObjectKey(_camera),
        camera: _camera!,
        faceFinder: _faceFinder!,
        encode: widget.encode,
        onPhotos: (photos) => unawaited(_register([for (final photo in photos) photo.jpeg])),
        onCancel: () => setState(() => _step = _Step.consent),
        onOpenSettings: ref.read(locationGatewayProvider).openAppSettings,
      );
    }
    final arabic = isArabic(context);
    return Scaffold(
      body: SafeArea(
        child: switch (_step) {
          _Step.sending => _sending(arabic),
          _Step.registered => _registered(arabic),
          _Step.refused => _refusedView(arabic),
          _Step.consent || _Step.camera => _consent(arabic),
        },
      ),
    );
  }

  Widget _consent(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.face_rounded, circle: TapInColors.surface, color: TapInColors.ink),
      Text('face.consent_title'.tr(), style: TapInText.title(arabic: arabic)),
      Text('face.consent_body'.tr(), style: TapInText.body(arabic: arabic)),
    ],
    bottom: [
      FilledButton(key: const Key('face.agree'), onPressed: _startGuide, child: Text('face.agree'.tr())),
      OutlinedButton(key: const Key('face.not_now'), onPressed: _decline, child: Text('face.not_now'.tr())),
    ],
  );

  Widget _sending(bool arabic) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(),
        if (!_checking) ...[
          const SizedBox(height: TapInSpace.s4),
          Text('face.sending'.tr(), style: TapInText.body(arabic: arabic)),
        ],
      ],
    ),
  );

  Widget _registered(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.check_rounded, circle: TapInColors.success, color: TapInColors.ink),
      Text('face.registered'.tr(), style: TapInText.title(arabic: arabic)),
      Text('face.registered_body'.tr(), style: TapInText.body(arabic: arabic)),
    ],
    bottom: [
      FilledButton(key: const Key('face.continue'), onPressed: widget.onDone, child: Text('face.continue'.tr())),
    ],
  );

  Widget _refusedView(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.close_rounded, circle: TapInColors.danger, color: TapInColors.surfaceRaised),
      Text('face.consent_title'.tr(), style: TapInText.title(arabic: arabic)),
      NoticeCard(key: const Key('face.refused'), kind: NoticeKind.danger, title: _message),
    ],
    bottom: [
      FilledButton(key: const Key('face.try_again'), onPressed: _tryAgain, child: Text('common.try_again'.tr())),
      OutlinedButton(key: const Key('face.not_now'), onPressed: _decline, child: Text('face.not_now'.tr())),
    ],
  );
}

/// Round icon at the top of the consent, success and refusal views.
class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.circle, required this.color});

  final IconData icon;
  final Color circle;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(color: circle, shape: BoxShape.circle),
        child: Icon(icon, size: 36, color: color),
      ),
    );
  }
}
```

- [ ] **Step 4: Run** `flutter test test/features/face` → PASS (guide camera + registration screen).

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A14: Router opens the flow; Login explains Not now

**Files:** Modify `lib/app/router.dart`, `lib/features/login/login_screen.dart`. Tests: create `test/app/router_test.dart`; modify `test/features/login/login_screen_test.dart`.

- [ ] **Step 1: Failing tests.** Create `test/app/router_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/router.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/session/session.dart';

void main() {
  const url = 'https://acme.tapin360.co/nfc/api/v1';
  const employee = Employee(id: 17, name: 'Ahmed Ali');
  const loggedIn = Session(deviceId: 'dev-1', serverUrl: url, token: 'tok', employee: employee);
  final needsFace = loggedIn.withFaceCheck(const FaceCheck(isRequired: true), photoRequired: true);

  test('without face check, unchanged: company → login → home', () {
    expect(redirectFor(const Session(deviceId: 'dev-1'), Routes.home), Routes.company);
    expect(redirectFor(const Session(deviceId: 'dev-1'), Routes.customServer), isNull);
    expect(redirectFor(const Session(deviceId: 'dev-1', serverUrl: url), Routes.home), Routes.login);
    expect(redirectFor(loggedIn, Routes.login), Routes.home);
    expect(redirectFor(loggedIn, Routes.company), Routes.home);
    expect(redirectFor(loggedIn, Routes.home), isNull);
    expect(redirectFor(loggedIn, Routes.settings), isNull);
  });

  test('face check on, no face: every page goes to the registration flow', () {
    for (final location in [Routes.home, Routes.history, Routes.settings, Routes.login, Routes.company]) {
      expect(redirectFor(needsFace, location), Routes.face, reason: location);
    }
    expect(redirectFor(needsFace, Routes.face), isNull);
  });

  test('registered: the flow stays open for "Face registered" (it leaves by itself); Home is open', () {
    final done = needsFace.withFaceCheck(const FaceCheck(isRequired: true, isRegistered: true));
    expect(redirectFor(done, Routes.face), isNull);
    expect(redirectFor(done, Routes.home), isNull);
  });

  test('Not now → logged out → login; switched off → Home shows that block', () {
    expect(redirectFor(needsFace.loggedOut(expired: false, faceDeclined: true), Routes.face), Routes.login);
    expect(redirectFor(needsFace.switchedOff(), Routes.home), isNull);
  });
}
```

In `test/features/login/login_screen_test.dart`, change `pump` to

```dart
  Future<void> pump(
    WidgetTester tester, {
    bool expired = false,
    bool faceDeclined = false,
    Locale locale = const Locale('en'),
  }) async {
```

with `session: Session(deviceId: 'dev-1', serverUrl: base, expired: expired, faceDeclined: faceDeclined),`, and add after `'a session ended by 401 explains why'`:

```dart
  testWidgets('after Not now on face check: "Ask HR about face check."', (tester) async {
    await pump(tester, faceDeclined: true);
    expect(find.text('Ask HR about face check.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('after Not now on face check, in Arabic', (tester) async {
    await pump(tester, faceDeclined: true, locale: const Locale('ar'));
    expect(find.text('اسأل قسم الموارد البشرية عن التحقق من الوجه.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
```

- [ ] **Step 2: Run** `flutter test test/app/router_test.dart test/features/login/login_screen_test.dart` → FAIL (`redirectFor`, `Routes.face` not defined; no notice on Login).

- [ ] **Step 3: Router.** In `lib/app/router.dart`:
  - add `import '../features/face/face_registration_screen.dart';` after `import '../features/company/company_screen.dart';`;
  - in `Routes`, after `static const settings = '/home/settings';` add `static const face = '/face';`;
  - after the `Routes` class, add:
    ```dart
    /// Where the router sends [session] at [location] (null: stay). Company (or custom server) →
    /// Login → Home; while face check needs a face, the registration flow instead of everything
    /// else (face check §4.1). The flow leaves by itself ("Face registered" → Continue), so
    /// `/face` stays open once the face is registered.
    String? redirectFor(Session session, String location) {
      if (!session.hasServer) return location.startsWith(Routes.company) ? null : Routes.company;
      if (!session.isLoggedIn) return location == Routes.login ? null : Routes.login;
      if (session.needsFaceRegistration) return location == Routes.face ? null : Routes.face;
      if (location.startsWith(Routes.company) || location == Routes.login) return Routes.home;
      return null;
    }
    ```
  - in `routerProvider`, replace
    ```dart
        if (previous?.isLoggedIn != next.isLoggedIn || previous?.hasServer != next.hasServer) {
    ```
    with
    ```dart
        if (previous?.isLoggedIn != next.isLoggedIn ||
            previous?.hasServer != next.hasServer ||
            previous?.needsFaceRegistration != next.needsFaceRegistration) {
    ```
  - replace the whole `redirect: (context, state) { … },` with
    ```dart
        redirect: (context, state) => redirectFor(ref.read(sessionProvider), state.matchedLocation),
    ```
  - in `routes`, after the `Routes.login` route add:
    ```dart
          GoRoute(
            path: Routes.face,
            builder: (context, _) => FaceRegistrationScreen(onDone: () => context.go(Routes.home)),
          ),
    ```

- [ ] **Step 4: Login notice.** In `lib/features/login/login_screen.dart`, after

```dart
              if (session.expired) NoticeCard(kind: NoticeKind.warning, title: 'login.expired'.tr()),
```

add

```dart
              if (session.faceDeclined) NoticeCard(kind: NoticeKind.info, title: 'face.ask_hr'.tr()),
```

- [ ] **Step 5: Run** `flutter test test/app test/features/login` → PASS.

**Checkpoint:** `flutter analyze lib test` → `No issues found!`.

---

### Task A15: App gates

- [ ] **Step 1:** `cd /Users/macbook/workspace/tapin360/TapIn360-App-face && flutter analyze lib test` → `No issues found!`.
- [ ] **Step 2:** `flutter test` (alone on the machine) → `+531: All tests passed!` (baseline 420 + 111 new). Report the real count.
- [ ] **Step 3:** `flutter test test/core/l10n_keys_test.dart` → PASS. Every literal `face.*` key used in `lib/` exists in EN and AR.
- [ ] **Step 4:** `git -C /Users/macbook/workspace/tapin360/TapIn360-App-face status --short`. The list must match the **App files** map at the top: the new `lib/core/face/`, `lib/features/face/`, the new test files, and the modified files. Nothing in `pubspec.yaml`, `ios/` or `android/`. **No commit** (the owner commits after his phone test).
- [ ] **Step 5: Agent A report:** files changed, test counts before and after, anything not done and why. Also the device checks that tests cannot cover, for Part R:
  - the blink is detected at check-in and at registration on the Samsung and the iPhone 17 (front camera, `camera_avfoundation 0.11.0+1`);
  - head-turn left/right passes on both platforms;
  - the shutter fallback after 10 s with glasses;
  - photo 1 and photo 2 are straight and sharp;
  - Arabic on a real screen.

---

## Part W — Privacy policy and store documents

### Task W1: Privacy policy (website, EN + AR)

**Files:** Modify `~/workspace/tapin360/TapIn360-Website/data/legal/app-privacy.ts` (branch `feature/app-1.1-privacy`).

- [ ] **Step 1:** Read the whole file. Replace the section `id: "face-check"` (heading "The face check: no face recognition", around lines 108–120) and every sentence that says the app or the servers do not create a face template or analyse faces (around lines 114–118), in both languages, with a section `id: "face-check"`, heading "Face check (only if your employer turns it on)" / «التحقق من الوجه (فقط إذا فعّله صاحب العمل)», saying, in plain words:
  - Without face check, nothing changes: the phone only checks that the photo shows exactly one face (ML Kit face detection, on the phone); no face template is made.
  - With face check (the employer's choice, per company; an employee can be exempted): the app first asks for consent; it then takes two photos while you look straight and blink, and asks you to turn your head (this happens on the phone). Your employer's TapIn360 server makes a face template (128 numbers) from the two photos and keeps it, with the first photo, in your employer's own database. At each check-in the server compares the check-in photo with the template; if they do not match twice, the next attempt is saved and sent to HR for review.
  - The template is never sent to TapIn360's own account system, to the phone or to any other company; it is not used for anything but attendance. It is deleted when HR resets your face or when you leave (your employee record is archived).
  - If you do not agree, the app logs you out and you can ask HR for another arrangement (an exemption).
- [ ] **Step 2:** Update the "What the TapIn360 app collects" summary (line ~16) and the employer-settings sentence (line ~41) to mention face check as one of the employer's settings.
- [ ] **Step 3:** Bump the page's `updated` date to the release date. Run the website's own checks (`npm run lint` and `npm run build` in `TapIn360-Website`) → both succeed. Do not deploy (owner's OK needed).

### Task W2: Store documents

**Files:** Modify the "For 1.1.0" sections of `~/workspace/tapin360/AppStore-Listing-TapIn360.md` and `~/workspace/tapin360/PlayStore-Listing-TapIn360.md`.

- [ ] **Step 1:** What's new (EN/AR): add "Face check: your employer can ask you to register your face once; each check-in photo must then match."
- [ ] **Step 2:** Apple App Privacy: add **Sensitive Info** (biometric data: the face template made from the registration photos) — linked to the user, used for App Functionality, not used for tracking. Google Play Data safety: note to re-check the data types against the form when filling it in (photos already declared; mark the purpose "App functionality").
- [ ] **Step 3:** Review notes (both stores): explain face check (off by default, the employer turns it on); the review account (seat 1003 on demo-co) is **exempt**, so the reviewer is never blocked. Add to the owner's release checklist: before submitting, confirm Face check is off on demo-co or seat 1003 is exempt.

---

## Part R — Review, device test, release

### Task R1: Code review

- [ ] Dispatch a code-review agent over both diffs (`git -C ~/workspace/tapin360/TapIn360-Client-face diff feature/checkin-methods...` plus untracked files; `git -C ~/workspace/tapin360/TapIn360-App-face diff 8873656` plus untracked files) with the spec. Fix every confirmed finding; re-run the full test gates of Parts O and A.

### Task R2: Full gates

- [ ] Odoo: full `nfc_attendance` + `tapin_tenant` test run on a fresh database (Part O final task) → 0 failed (the known environment failures — rtlcss not installed globally, the safety-net test that needs `tapin_master` in the same database — are listed and unchanged).
- [ ] App: `flutter analyze` → no issues; `flutter test` → all pass.
- [ ] Fresh install check: an empty database with `nfc_attendance,tapin_tenant` installs cleanly **with** and **without** OpenCV in the virtualenv (without: the Face check switch is refused with the "not ready" message).

### Task R3: Owner's device test (local setup)

- [ ] Install `opencv-python-headless` + `numpy` (versions from Task O1) in `~/workspace/venv/venv20`, upgrade `nfc_attendance` on the owner's test pool (`centrix-test`, `centrix-test-ar`) **only after asking the owner** (it restarts his test servers), switch Face check on for `centrix-test`.
- [ ] Build the LOCAL-MASTER test APK from `TapIn360-App-face` (version 1.1.0, next build number) and install it in place on the Samsung (`adb install -r`), and the iPhone build with `xcrun devicectl device install app` (one platform at a time).
- [ ] Owner checklist (add to `~/workspace/desktop-files/TapIn360 Test/Final-test-setup.md`): consent → register; check-in with blink; a colleague tries the owner's phone → refused twice, third saved with Face review; HR sees both photos and Mark reviewed; Reset face → register again; exempt employee; offline mismatch → flagged; Arabic.

### Task R4: Release (after the owner's OK)

- [ ] Owner commits A+B+C; version `1.1.0+<next>` in `pubspec.yaml`; store builds from committed code (iOS via `flutter build ipa` + Organizer; Android AAB signed with the upload key, default production master).
- [ ] Server deploy of B + C (pool: install `opencv-python-headless`, `numpy`; upgrade `nfc_attendance`, `tapin_tenant`; rebuild the template database; master: upgrade `tapin_master` to 1.3) — only with the owner's OK.
