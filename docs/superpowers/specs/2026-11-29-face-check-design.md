# Face check (face registration and matching at check-in): design

Date: 2026-11-29. Status: approved by the product owner, part by part (feature C of the A → B → C
series; A = QR from gallery, B = check-in methods). Owner decision: A, B and C are released together
in one store update.

Repositories: `TapIn360-Client` (Odoo 20 modules `nfc_attendance`, `tapin_tenant`),
`TapIn360-App` (Flutter), `TapIn360-Website` (privacy policy). `TapIn360-Master` does not change.
Base specs: `2026-11-17-nfc-attendance-design.md` (§15 = check-in photo) and
`2026-11-27-checkin-methods-design.md`.

## 1. Goal

Today a check-in can carry a selfie ("require photo"): the phone checks that exactly one face is in
it (ML Kit face *detection*), the server stores it. Nobody checks *whose* face it is, so an employee
can hand their phone and PIN to a colleague (buddy check-in).

Face check: each employee registers their face once in the app; every check-in photo is compared
with it on the customer's server; a check-in whose face does not match is refused at the door, and
after repeated failures it is saved for HR to review.

## 2. Decisions (product owner, 2026-11-29)

| # | Decision |
|---|---|
| D1 | **No match → block, retry, then flag.** The first two failed tries within 10 minutes are refused ("try again"); a third failed try is saved and marked **Face review** for HR. Nobody is stuck at the door. |
| D2 | **Registration in the app, first one counts** (like the first phone today). HR sees every registered face and can **Reset face**; the employee then registers again. HR does not register faces in the backend. |
| D3 | **Company switch + HR exemptions.** HR turns Face check on in TapIn360 Settings; it then applies to every employee on every check-in (card tap and button, every check-in method). HR can exempt one employee (face covering, medical) on the Employees form. |
| D4 | **Included in the plan.** No price, no master change; every customer can switch it on. |
| D5 | **Matching on the customer server** (`nfc_attendance`), with OpenCV: YuNet finds the face (MIT licence), SFace compares it (Apache 2.0 licence), int8 models shipped inside the module. Not on the phone, not a cloud service. |
| D6 | **Liveness on the phone** with the ML Kit face detection the app already has: registration = blink + head turn left and right; each check-in = one blink before the photo is taken. |
| D7 | **Offline check-ins are never refused for the face**: matched when they reach the server; no match → saved with Face review. |
| D9 | **Added 2026-11-29 (code review):** an **exempt** employee still takes the check-in photo when photos are required, but the phone does not insist on a fully visible face (face covering, e.g. niqab); `photo.faces` may be 0. Applies whether or not Face check is on. |
| D8 | **Privacy:** the face template and reference photo live only in the customer's own database (never on the master, a phone or a third party); deleted on Reset face and when the employee is archived; consent is asked in the app and recorded. |

## 3. Customer backend (`nfc_attendance`, `tapin_tenant`)

### 3.1 Settings (company)

- `res.company.nfc_face_check` (Boolean, default False) and `nfc_face_check_since` (Datetime, set
  each time it is switched on), shown in Configuration → TapIn360 Settings as **Face check** with
  the note: "Employees register their face once in the app; each check-in photo must match. Exempt
  employees on their Employees form."
- Switching it on also switches on `nfc_photo_required` (a face check needs the photo); switching
  photos off while Face check is on is refused with a clear message.
- Switching it on is refused with "Face check is not ready on this server. Contact TapIn360
  support." when the face engine cannot load (§3.5).
- One database per customer, so the match threshold is a system parameter
  `nfc_attendance.face_match_threshold` (default 0.363 = OpenCV's cosine threshold for SFace),
  changed only by TapIn360 support.

### 3.2 Employee

New fields on `hr.employee`:

| Field | Type | Who |
|---|---|---|
| `nfc_face_template` | Binary (128 float32 = 512 bytes, unit length), not an attachment | system only (`base.group_system`); never in any API or view |
| `nfc_face_photo` | Image (the first registration photo, 640 px) | HR (attendance officers read, client admin / support edit through Reset) |
| `nfc_face_registered_at` | Datetime | HR read |
| `nfc_face_consent_at`, `nfc_face_consent_app` | Datetime, Char (app version) | HR read |
| `nfc_face_exempt` | Boolean | client admin / support edit, HR read |
| `nfc_face_status` | computed: `off` (company switch off) / `exempt` / `not_registered` / `registered` | list column + filter |

- **Reset face** button (confirmation: "Delete this face? The employee registers again at the next
  check-in."): clears template, photo, registered and consent fields. Client admin and support only.
- Archiving an employee clears the same fields (D8). Restoring does not bring them back.
- Employees list: filter **Face not registered** (switch on, not exempt, no template).

### 3.3 What is recorded (`nfc.punch`)

- `face_result`: `none` (no face check) / `match` / `mismatch` / `no_face` / `skipped` (queued
  before Face check was switched on); `face_score` (Float, cosine similarity).
- `face_review` (Boolean) with `face_reviewed_by` / `face_reviewed_at`; **Mark reviewed** button
  (client admin, support, attendance officers) clears the flag. If it really was someone else, HR
  corrects or deletes the attendance as today.
- The tap form shows the check-in photo next to the employee's registered face and the score.
- Attendances: filter **Face review** (taps and attendances with a tap under review); the dashboard
  shows the number waiting.

### 3.4 Rules at check-in (`POST /punch`)

Face check **applies** when the company switch is on and the employee is not exempt. It runs **last,
just before the tap is recorded** (after the device, place, time, minimum-gap and action checks such
as "already checked in"), so a tap refused for another reason never counts as a failed face try and
the matching cost is paid only once.

1. Offline tap made before `nfc_face_check_since` → `face_result = skipped`, accepted (as photos do).
   Any other offline tap that cannot be compared (no `face` object from an old app, or no template
   yet) → `face_result = skipped`, accepted with `face_review = True` (D7: offline is never refused
   for the face). Rules 2 and 3 below apply to online taps only.
2. No `face` object in the payload (an app that cannot do face check: the new app sends one with
   every punch, §4.2) → refused `422 update_app`: "Update the TapIn360 app to check in." The blink
   is the phone's liveness check only; the server matches the face whether `blink` is true or false.
3. Employee has no template → refused `409 face_registration_required`: "Register your face to check
   in." (the app opens registration).
4. Server finds the face in the photo (YuNet; the largest face if several) and compares (SFace,
   cosine ≥ threshold → `match`).
5. `mismatch` or `no_face`:
   - **online**: count this employee's taps refused with `face_mismatch` in the last 10 minutes.
     Fewer than 2 → refused `422 face_mismatch` ("Your face doesn't match. Face the camera in good
     light and try again." / for `no_face`: "No face found in the photo. Face the camera and try
     again.") with `tries_left`. Otherwise (third try) → accepted with `face_review = True` and the
     message "Saved and sent to HR for review."
   - **offline**: accepted with `face_review = True` (D7).
6. `face_mismatch` refusals keep the photo as evidence but **do not store the `client_uuid`** (like
   the device check), so the app resends the same tap with a new photo.

A modified app that marks every tap as offline only moves its mismatches to HR review; it cannot
check in silently as someone else.

### 3.5 Face engine (`nfc_attendance/face/`)

- `engine.py`: lazy `import cv2, numpy`; loads `face_detection_yunet_2023mar_int8.onnx` and
  `face_recognition_sface_2021dec_int8.onnx` once per worker process; `template(image_bytes) ->
  bytes | None` (exactly one face required at registration), `best_face_template(image_bytes)`,
  `similarity(a, b) -> float`; `available()` → False when OpenCV or a model file is missing. The
  licences (MIT, Apache 2.0) are shipped next to the model files.
- Python packages on the customer server: `opencv-python-headless` and `numpy` (versions pinned in
  the plan, checked against Python 3.12). Without them the module still installs and runs; only the
  Face check switch is refused (§3.1).
- Rule tests use a stand-in engine; one engine test uses public-domain face photos (same person
  twice, a different person) as small test fixtures.

### 3.6 Registration API

`POST /nfc/api/v1/face/register` (same token and device checks as `/punch`):

```json
{"photos": ["<base64 JPEG>", "<base64 JPEG>"], "consent": true, "app_version": "1.1.0", "device": {...}}
```

- Two straight photos (taken before and after the blink). Each must hold exactly one face, and the
  two must match each other; template = the normalised mean of both; `nfc_face_photo` = the first.
- `200 {"registered": true}`; `409 already_registered` ("Your face is already registered. Ask HR to
  reset it."); `422 no_face` / `two_faces` / `face_photos_differ` / `invalid_photo` /
  `consent_required`; `409 face_check_off` when the switch is off or the employee is exempt.

### 3.7 Login and status

`settings` of `/login` and `/status` gains `"face_check": {"required": bool, "registered": bool, "exempt": bool}`;
`photo_required` is true whenever `required` is. `exempt` = the employee's Exempt box (whatever the
company switch): the app then takes the check-in photo without the full-face rule (D9).

## 4. App (`TapIn360-App`)

### 4.1 Registration flow

After login or a status refresh with `required && !registered`:

1. **Consent screen**: "Your company uses face check. TapIn360 stores a face template on your
   company's TapIn360 server, only for attendance. HR can delete it; it is deleted when you leave."
   Buttons **Agree** / **Not now** (Not now → logged out, "Ask HR about face check.").
2. **Camera guide** (front camera, the existing camera session and ML Kit finder): "Look straight"
   → photo 1 → "Blink" (eyes open → closed → open) → photo 2 → "Turn your head to one side" → "Now turn your head to the other side" (the first turn may go
   either way: the yaw sign differs between platforms) (head yaw from ML Kit). Each step shows progress; a lost face restarts the step.
3. Sends both photos (640 px JPEG, as check-in photos) to `/face/register` → **Face registered**.
   Server refusals are shown with **Try again**.

### 4.2 Check-in

- When face check is required, the check-in camera waits for **one blink** before it takes the
  photo (hint "Blink to take the photo"). Every punch sends `"face": {"blink": true|false}` (false
  when face check was not required on the phone), so the server can tell this app from an old one.
- On `photo_required` or `face_registration_required` the app refreshes `/status` first, so a switch
  turned on since the last refresh is picked up.
- `face_mismatch` → message with **Try again** (opens the camera again, resends the same tap with
  the new photo). `face_registration_required` → registration flow. Success with
  `face_review` → "Saved and sent to HR for review."
- Offline: unchanged (the queued punch carries the photo and the `face` object).
- Exempt employees and companies with the switch off see no change.

### 4.3 Texts

All new texts in English and Arabic (`face.*` keys), checked for fit in Arabic.

## 5. Privacy, website and stores

- Website privacy policy and any "not face recognition" sentence (TapIn360-Website): describe face
  check (what is stored, where, who can delete it, deletion when the employee leaves, consent).
  Deploying the website needs the owner's OK.
- Apple App Privacy: add **Sensitive Info** (biometric data) next to Photos, linked to the user, used
  for app functionality, not for tracking. Google Play Data safety: re-check the form for a matching
  data type when filling it in. Both review notes explain face check.
- **App Review seat 1003 stays exempt** (or Face check stays off on demo-co) so the reviewer is never
  blocked.
- Recommended to the owner: a short legal check of Kuwait's data privacy rules for biometric data
  (the consent screen covers the usual consent requirement).

## 6. Tests

- **Server** (`nfc_attendance`): switch on/off and photo coupling; engine missing; exempt; not
  registered; old app (`update_app`); match; mismatch tries 1–2 refused (client_uuid not stored),
  third accepted with Face review; `no_face`; offline mismatch flagged; offline tap queued before the
  switch skipped; registration (two photos, one face each, photos differ, already registered,
  consent); Reset face; archive clears; access rights (template unreadable, who can reset / exempt /
  review); Arabic texts; real-engine test with public-domain photos.
- **App**: consent screen; registration steps with a fake face finder (blink, yaw, lost face);
  blink-before-photo; mismatch retry; registration required → flow; Face review message; Arabic fit.
- **Devices**: Samsung and iPhone with real people — the owner registers; a colleague tries the
  owner's phone (refused twice, third try saved with Face review); exempt employee; offline mismatch.

## 7. Rollout

- The new app works against servers without face check (no `face_check` in settings → nothing
  changes); old apps are unaffected while the switch is off. Order: server update (with OpenCV and
  numpy installed on the pool server and the template database rebuilt) and app release in any
  order; customers switch Face check on afterwards. Server deploys only with the owner's OK.
- Build order: A and B committed locally first (after the owner's A+B test and OK, no push); C is
  built on top of B, with an Odoo agent and a Flutter agent in parallel, then a code-review agent,
  in a new session.

## 8. Out of scope

Paid add-on; matching on the phone; cloud services; protection against video replay or masks
(beyond the blink and head-turn checks); several templates per employee; HR registering faces in
the backend; face login instead of the PIN; master changes.
