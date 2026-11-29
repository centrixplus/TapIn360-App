# Check-in methods (card, card or GPS, anywhere): design

Date: 2026-11-27. Status: approved by the product owner, section by section (feature B of the
A → B → C series; A = QR from gallery, C = face registration and matching).

Repositories: `TapIn360-Client` (Odoo 20 modules `nfc_attendance`, `tapin_tenant`),
`TapIn360-Master` (`tapin_master`), `TapIn360-App` (Flutter). Base spec:
`docs/superpowers/specs/2026-11-17-nfc-attendance-design.md` (section numbers below refer to it).

## 1. Goal

Today every check-in needs an NFC card tap: the server looks up the card, then checks the phone's
GPS against the card's point and radius. Two new needs:

- Some employees must be able to check in and out **from anywhere**, without a card (field staff).
- Some employees must be able to check in and out **without a card, inside a site's GPS radius**
  (for example 100 m or 500 m), including at sites that have no card at all.

## 2. Decisions (product owner, 2026-11-27)

| # | Decision |
|---|---|
| D1 | One radius per site, used for card taps and button check-ins alike. Sites without a card (map point + radius) exist. **Amended 2026-11-29 (device test):** TapIn360 sets up every site — card sites through the master's sync, GPS-only sites by TapIn360 support (the Odoo administrator) after the client pays through Add locations. Client HR only corrects a site's name, point, radius and note (no New, Delete, Archive, Duplicate). |
| D2 | A Card-or-GPS employee may check in at **any** active site of the company (nearest site wins). No per-employee site lists. |
| D3 | Anywhere employees: location is **required** and recorded; inside a site's radius the site is recorded, otherwise "Outside sites" with how far outside the nearest site's area (amended 2026-11-29, see D7). |
| D4 | A GPS-only site **counts as one paid location**, like a card. |
| D5 | The app shows a live site status ("At Centrix Office" / "1.1 km outside Centrix Office"); for Card-or-GPS the button is active only inside a radius. |
| D7 | **Added 2026-11-29 (device test):** outside a site, every message shows how far outside its **area** the phone is (distance to the point minus the radius), and outside every site the site whose area is nearest is named. Card refusals use the tapped card's site; button refusals and "Outside sites" the nearest area. The API field `distance_m` and the punch's Distance (m) stay the distance to the point. |
| D6 | Model approach: the existing `nfc.attendance.card` record becomes a **site** whose card UID is optional (no new model, no data migration of existing cards). |

## 3. Customer backend (`nfc_attendance`, `tapin_tenant`)

### 3.1 Sites (`nfc.attendance.card`)

- `card_uid`: no longer required. Empty → **GPS-only site**. `normalize_card_uid` returns `False`
  (not `''`) for an empty value, so several GPS-only sites never collide on `UNIQUE(card_uid)`
  (PostgreSQL allows many NULLs). `_check_card_uid` only validates a non-empty UID.
- New computed, stored `site_type`: `card` / `gps` (from `card_uid`), shown as a list column and a
  search filter.
- New constraint: a GPS-only site must have a map point (`location_state == 'ready'`); a card site
  may still be registered without one (`site_not_ready` as today).
- Labels: model description "Site"; menu "NFC Cards" → **Sites**; field `name` stays "Site";
  `hr.attendance.in_nfc_card_id` / `out_nfc_card_id` strings become "Check-In Site" / "Check-Out
  Site" (technical names unchanged).
- `tapin_tenant` lock (`_tapin_registration_locked`): only applies to records **with** a card UID.
  HR (attendance officers with the existing site-edit rights) can create, edit, archive, restore and
  delete GPS-only sites. Creating a card site, setting a card UID on a GPS-only site, or clearing the
  UID of a card site stays refused in a managed database ("NFC cards are registered by TapIn360…").
- `_tapin_check_location_limit` (constraint on `active`) also fires on create of GPS-only sites;
  it already counts through `_tapin_usage`.

### 3.2 Employee check-in method

- `hr.employee.nfc_checkin_method`: Selection `card` ("Card"), `card_or_gps` ("Card or GPS"),
  `anywhere` ("Anywhere"); required, default `card` (all existing employees become `card` on upgrade:
  no behaviour change). Group `hr_attendance.group_hr_attendance_officer`, own prefetch group like the
  other NFC fields (see `hr_employee.py` note about `hr.employee.public`).
- Shown on the employee form's TapIn360 / NFC section and as an optional column in the employee list
  (mass edit from the list). Write access: same check as `action_nfc_unlock` (`_nfc_check_officer`).

### 3.3 What is recorded

- `nfc.attendance.punch`: new `method` Selection `card` / `gps` / `anywhere` (the method the
  server applied: `card` for card taps, the employee's method for button check-ins), `card_id`
  label "Site" (the matched site, also for button check-ins), new reject codes `card_required`,
  `no_sites`.
- `hr.attendance`: new `in_nfc_method` / `out_nfc_method` (same selection), shown in the attendance
  list and as dashboard filters. `in_mode` / `out_mode` stay `nfc` (the TapIn360 app). 
  `in_location` / `out_location`: the site name, or for an Anywhere check-in outside every site
  "Outside sites · 1.23 km (1,234 m) from Centrix Office" (just "Outside sites" when the company has
  no site with a map point). `in_nfc_card_id` / `out_nfc_card_id` empty in that case.
- Dashboard (`nfc_dashboard.py`) and exports: method column/filter; "Outside sites" rows grouped
  under "Outside sites".

### 3.4 Billing (`tapin_tenant` + `tapin_master`)

- Client `_tapin_usage()`: `locations` = active cards + active GPS-only sites (the current
  `search_count([])` already counts both once GPS sites exist); new key `gps_sites` = active GPS-only
  sites. Reported to the master in every setup/sync reply (`usage`).
- Client card sync (`_tapin_apply_cards`, `_tapin_cards_state`): consider **only records with a
  card UID**. Without this, every GPS-only site maps to the key `False`, is "not in the master's list"
  and gets archived, and `_tapin_cards_state` would send UID-less cards to the master.
- Master `tapin.tenant`: new `usage_gps_sites` (from `usage.gps_sites`, default 0 for older clients).
  `tapin.card._check_location_limit`: active cards + `tenant.usage_gps_sites` ≤ `tenant.locations`;
  message "… can have at most N active NFC cards (M locations are GPS-only sites) …". Tenant form and
  customer area show used locations as "3 cards + 2 GPS sites".
- Renewal/downgrade checks already compare `usage_locations`, which now includes GPS-only sites.
- Race (client adds a GPS site while TapIn360 staff add a card): the client's own limit check and the
  sync's `card_errors` report keep the database within the plan; no extra locking.

## 4. Server API (`/nfc/api/v1`, additive)

### 4.1 Login and status

`settings` (login and status) gains, per employee:

```json
"settings": {
  "punch_mode": "auto",
  "photo_required": true,
  "checkin_method": "card_or_gps",
  "sites": [{"id": 7, "name": "Centrix Office", "lat": 29.3759, "lng": 47.9774, "radius_m": 100}]
}
```

- `sites`: active sites of the employee's company with a map point (cards and GPS-only), only when
  `checkin_method` is not `card` (`[]` otherwise). Card UIDs are never sent.
- `_nfc_settings(company)` becomes `_nfc_settings(employee)`.

### 4.2 `POST /punch`

- `card_uid` optional. Present → card tap, unchanged rules (§7.3), for every method; `method` =
  `card`. Absent or `null` → **button check-in**. Present but not a non-empty string → `bad_request`
  as today.
- Button check-in order of checks: the existing steps 1–2 (token, device, client_uuid, replay),
  parse, photo (§15) unchanged; step 3 (card) is replaced by:
  1. employee method `card` → 422 `card_required`: "Your check-in method is the NFC card. Tap the
     card or ask HR."
  2. location missing → `location_required`; mocked → `mock_location` (both methods).
  3. sites = active sites of the company with a map point. Nearest = smallest haversine distance.
  4. `card_or_gps`: no sites → 422 `no_sites` "Your company has no sites set up yet. Ask HR.";
     nearest distance > radius + min(accuracy, 50 m) → `out_of_range` with today's message and
     `distance_m` ("You are 1.23 km (1,234 m) from Centrix Office. Move closer to the site.");
     otherwise site = nearest (with several sites in range, the nearest one).
  5. `anywhere`: site = nearest if inside its radius (same rule), else none (location text
     "Outside sites · …").
  Then steps 6–9 (event time, gap, action, record) unchanged. Success `site` = site name or the
  "Outside sites" text; message "Checked in at 08:59 — Centrix Office" / "… — Outside sites".
- New reject codes in `REJECT_CODES`: `card_required` ("Card required"), `no_sites` ("No sites").
- Arabic for all new server texts in `nfc_attendance/i18n/ar.po`:
  - "Your check-in method is the NFC card. Tap the card or ask HR." → «طريقة تسجيل حضورك هي بطاقة NFC. المس البطاقة أو راجع قسم الموارد البشرية.»
  - "Your company has no sites set up yet. Ask HR." → «لم تُعِدّ شركتك أي موقع بعد. راجع قسم الموارد البشرية.»
  - "Outside sites" → «خارج المواقع»; "Outside sites · %(distance)s from %(site)s" → «خارج المواقع · على بعد %(distance)s من %(site)s»
  - "You are %(distance)s from %(site)s. Move closer to the site." → «أنت على بُعد %(distance)s من %(site)s. اقترب من الموقع.» (new msgid; the card version "… Move closer to the card." stays for card taps)

### 4.3 Compatibility

- App 1.0.0 always sends `card_uid`: unchanged.
- New app + server without this change (custom/on-premise servers): no `checkin_method` in
  `settings` → the app treats the employee as `card` and never sends a card-less punch.

## 5. App (`TapIn360-App`)

### 5.1 Data

- `settings.checkin_method` and `settings.sites` parsed in `api_models.dart`; kept in the session
  (`session.dart` / `session_store.dart`) so they survive restarts and offline use. Unknown or
  missing method → `card`.
- Refresh: at login, whenever Home becomes visible or the app returns to the foreground (existing
  status refresh), and after every punch reply. A `card_required` rejection triggers a status refresh
  and shows the card UI.

### 5.2 Site status (pure Dart, unit-tested)

- `siteStatus(fix, sites, method)` → `at(site)`, `near(site, distance)` (Card or GPS, outside),
  `outside(site?, distance)` (Anywhere, outside), `noFix`, `locationOff`.
- Inside rule = server rule: haversine distance ≤ radius + min(accuracy, 50 m). Nearest site wins.
- Distance text: under 1,000 m "350 m" / «350 م»; from 1 km "1.2 km" / «1.2 كم».

### 5.3 Home screen

- Method `card`: unchanged.
- `card_or_gps` / `anywhere`:
  - Status line under the status card: "At Centrix Office" (success colour), "1.2 km from Centrix
    Office" (warning), "Outside sites · 1.2 km from Centrix Office" (neutral, Anywhere), "Finding
    your location…". Location off or denied: the existing location banner, button disabled.
  - Primary button **Check in** / **Check out** (automatic mode: one button, label from the current
    state; manual mode: two buttons, the existing manual choice). Card or GPS: enabled only when the
    status is `at`; Anywhere: enabled when there is a GPS fix. Disabled while a check-in is
    processing.
  - Card tapping keeps working: Android listens for cards as today; iPhone keeps "Scan card" as a
    secondary button. The "no NFC" banner is hidden for these methods (phones without NFC and iPads
    are usable).
- Pressing the button runs the tap flow without a card (a new card-less entry point on
  `TapService` sharing the existing steps): photo when required → GPS fix → queue (`buildPunchBody` with no `card_uid`) → send →
  result overlay (site or "Outside sites"). Offline: saved and sent later like a tap.

### 5.4 Texts (EN / AR, new keys under `home`)

| Key | English | Arabic |
|---|---|---|
| `site_at` | At {site} | في {site} |
| `site_near` | {distance} from {site} | على بعد {distance} من {site} |
| `site_outside` | Outside sites · {distance} from {site} | خارج المواقع · على بعد {distance} من {site} |
| `site_outside_none` | Outside sites | خارج المواقع |
| `site_finding` | Finding your location… | جارٍ تحديد موقعك… |
| `distance_m` | {n} m | {n} م |
| `distance_km` | {n} km | {n} كم |

The Check in / Check out labels reuse `home.check_in` / `home.check_out`.

### 5.5 Store and review

- Listing text: "Requires an iPhone with NFC (iPhone 7 or later) and location access." → "NFC
  (iPhone 7 or later) is needed for card check-in; location access is required." (same for
  Android, EN and AR). App Review notes: seat 1003 is set to **Anywhere**, so reviewers can do a
  real check-in with the button.
- No new permissions.

## 6. Tests

- `nfc_attendance` (Odoo `TransactionCase` / `HttpCase`, existing `tests/common.py`):
  GPS-only site create/edit/archive; map point required; two GPS-only sites coexist (no UNIQUE
  clash); button punch for each method × inside / outside / no sites / no location / mocked /
  offline / photo required / manual mode / already checked in; card tap unchanged for all methods;
  `settings` contains method and sites only for non-card methods; nearest-site selection with two
  sites in range; "Outside sites" location text; Arabic messages (`test_i18n`).
- `tapin_tenant`: HR may create a GPS-only site in a managed database but not a card site or a UID
  change; limit = cards + GPS sites; `_tapin_apply_cards` leaves GPS-only sites alone (including
  `cards_adopt`), `_tapin_cards_state` omits them; `usage.gps_sites` reported.
- `tapin_master`: card limit counts `usage_gps_sites`; usage stored from sync replies; old clients
  without `gps_sites` count 0.
- App: `siteStatus` and distance text; settings parsing and session persistence; punch body without
  `card_uid`; home widget tests per method and status in EN and AR; `card_required` → refresh;
  queue resend of a card-less punch; `flutter analyze` clean; full suite green.
- Install checks: fresh install of the modules on an empty Odoo 20 database; upgrade (`-u`) of a copy
  with existing cards, employees and attendances (everyone `card`, cards still work).
- Live: local copy of a customer backend over HTTP; on-device (iPhone + Android) with a GPS-only site
  near the office: one employee per method, inside, outside, offline then online.

## 7. Rollout

1. Customer backend modules (`nfc_attendance`, `tapin_tenant`), then `tapin_master`. App 1.0.0 keeps
   working (always sends a card).
2. App 1.1.0 (features A + B) to both stores with the listing change and seat 1003 = Anywhere.
3. No deploys to live servers while Google reviews 1.0.0 (4); every deploy needs the owner's OK.

## 8. Out of scope

Per-employee site lists, separate card / button radii, separate pricing for GPS-only sites, face
matching (feature C), geofenced automatic check-in.
