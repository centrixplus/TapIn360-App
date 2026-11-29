# Check-in Methods (Feature B) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Employees can check in with a NFC card (today), with the app's button inside any site's GPS radius ("Card or GPS"), or with the button anywhere ("Anywhere"); HR can create GPS-only sites, which count as paid locations.

**Architecture:** The existing `nfc.attendance.card` record becomes a *site* whose card UID is optional. `POST /punch` without `card_uid` is a *button check-in*: the server applies the employee's `nfc_checkin_method` and picks the nearest site whose radius holds the phone. `settings` (login and status) carries the method and the company's sites so the app can show a live site status and enable its Check in / Check out button. Client usage gains `gps_sites`; the master counts it against paid locations.

**Tech Stack:** Odoo 20 Community (Python 3.12, OWL 3, HOOT), Flutter 3.44 / Dart 3.12 (Riverpod, easy_localization).

**Spec:** `docs/superpowers/specs/2026-11-27-checkin-methods-design.md` (this worktree). Section numbers `§x.y` below refer to it.

---

## 0. Ground rules (read first)

- **No commits, no pushes, no deploys.** Leave every change uncommitted in the working tree; the owner tests first. Where the template says "Commit", do nothing.
- **Two builders, disjoint files:**
  - **Agent O (Odoo)** owns `~/workspace/tapin360/TapIn360-Client` and `~/workspace/tapin360/TapIn360-Master`, both on branch `feature/checkin-methods`.
  - **Agent A (App)** owns `~/workspace/tapin360/TapIn360-App-checkin` (git worktree of TapIn360-App, branch `feature/checkin-methods`).
  - Never edit the other agent's repos. **Never touch `~/workspace/tapin360/TapIn360-App`** (feature A is uncommitted there, waiting for the owner's device test).
- The JSON contract in section 1 is the only interface between the two parts. Do not change it on one side.
- Scratch space: `SCRATCH=/private/tmp/claude-501/-Users-macbook-workspace/cb3ffbb5-c5d7-4d88-8fd6-6f1c2190ddb7/scratchpad` (`$SCRATCH/odoo` for Agent O, `$SCRATCH/app` for Agent A).
- Live servers (karrix-prod, `*.tapin360.co`): never call or change them.

### Odoo commands (Agent O)

```bash
export SCRATCH=/private/tmp/claude-501/-Users-macbook-workspace/cb3ffbb5-c5d7-4d88-8fd6-6f1c2190ddb7/scratchpad/odoo
mkdir -p $SCRATCH
export ODOO=$HOME/workspace/odoo/odoo20/community          # pinned 0c02024d
export PY=$HOME/workspace/venv/venv20/bin/python
export CLIENT=$HOME/workspace/tapin360/TapIn360-Client
export MASTER=$HOME/workspace/tapin360/TapIn360-Master
export ADDONS=$ODOO/addons,$CLIENT,$MASTER                   # tapin_tenant needs centrix_backend_theme (Master repo)

# nfc_attendance alone, fresh DB (first run of the session, and the final gate)
dropdb --if-exists tapin_b_nfc
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_b_nfc -i nfc_attendance --test-enable \
  --test-tags /nfc_attendance --stop-after-init --http-port=8071 2>&1 | tee $SCRATCH/nfc.log | tail -30

# iterate on one class without reinstalling (module already installed in tapin_b_nfc)
$PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_b_nfc -u nfc_attendance --test-enable \
  --test-tags /nfc_attendance:TestButtonCheckIn --stop-after-init --http-port=8071 2>&1 | tail -30

# client pair (tapin_tenant inert or managed per test) — DB tapin_b_client
# master — DB tapin_b_master, -i tapin_master --test-tags /tapin_master
```

Success line to look for: `0 failed, 0 error(s) of N tests`. Ports 8071 (tests) and 8072 (live smoke) only. DB names `tapin_b_*` only.

### Flutter commands (Agent A)

```bash
cd ~/workspace/tapin360/TapIn360-App-checkin
flutter pub get
flutter test test/core/location/site_status_test.dart     # one file
flutter test                                              # full suite (baseline before you start: record the count)
flutter analyze lib test                                  # must say "No issues found!"
```

---

## 1. Shared contract (both agents)

### 1.1 `settings` in `POST /login` and `GET /status`

```json
"settings": {
  "punch_mode": "auto",
  "photo_required": true,
  "checkin_method": "card_or_gps",
  "sites": [{"id": 7, "name": "Centrix Office", "lat": 29.3759, "lng": 47.9774, "radius_m": 100}]
}
```

- `checkin_method`: `card` | `card_or_gps` | `anywhere`. App: missing or unknown → `card`.
- `sites`: active sites of the employee's company that have a map point (card sites and GPS-only sites), ordered by name, id. `[]` when the method is `card`. Never contains card UIDs.

### 1.2 `POST /punch`

- `card_uid` present (non-empty string) → card tap, rules unchanged (§7.3 of the base spec).
- `card_uid` absent or `null` → **button check-in**. The app omits the key.
- `card_uid` present but `""`, blank, or not a string → `400 bad_request`.

Button check-in, after the device / client_uuid / replay / parse / photo steps:

| Step | Outcome |
|---|---|
| employee method `card` | `422 card_required` "Your check-in method is the NFC card. Tap the card or ask HR." |
| no location | `422 location_required` (existing text) |
| mocked | `422 mock_location` (existing text) |
| sites in range (distance ≤ radius + min(accuracy, 50 m)) | the **nearest in-range** site is recorded |
| `card_or_gps`, no site at all | `422 no_sites` "Your company has no sites set up yet. Ask HR." |
| `card_or_gps`, none in range | `422 out_of_range` "You are 1.23 km (1,234 m) from Centrix Office. Move closer to the site." + `distance_m` (nearest site) |
| `anywhere`, none in range | 200, `site` = "Outside sites" |

Success body unchanged in shape: `{"result", "time", "site", "message"}`; `site` = site name or "Outside sites"; message "Checked in at 08:59 — Centrix Office" / "… — Outside sites".

### 1.3 New reject codes

`card_required`, `no_sites` (both `422`, final, like the other 422 codes).

---

## 2. File map

**TapIn360-Client / nfc_attendance**
- Modify `models/nfc_card.py` — optional UID, `site_type`, GPS-site constraint, `normalize_card_uid` → `False` when empty.
- Modify `models/hr_employee.py` — `nfc_checkin_method` + officer check on write.
- Modify `models/nfc_punch.py` — `PUNCH_METHODS`, `method`, new reject codes, `card_id` label.
- Modify `models/hr_attendance.py` — `in_nfc_method`, `out_nfc_method`, "Site" labels.
- Modify `models/nfc_api.py` — `_nfc_settings(employee)`, `_nfc_sites`, card / button place helpers, record.
- Modify `models/nfc_dashboard.py`, `report/attendance_dashboard_report.xml`, `static/src/dashboard/attendance_dashboard.{js,xml}`, `static/tests/attendance_dashboard.test.js`.
- Modify views: `nfc_card_views.xml`, `hr_employee_views.xml`, `hr_attendance_views.xml`, `nfc_punch_views.xml`, `menus.xml`.
- Modify `__manifest__.py` (version 1.1); create `migrations/1.1/post-migrate.py`.
- Modify `i18n/nfc_attendance.pot`, `i18n/ar.po`.
- Tests: create `tests/test_checkin_methods.py`; modify `tests/__init__.py`, `test_login.py`, `test_status_logout.py`, `test_punch.py`, `test_dashboard.py` (+ export tests if they compare whole rows).

**TapIn360-Client / tapin_tenant**
- Modify `models/nfc_card.py` (lock only card sites), `models/tapin_master_api.py` (sync ignores GPS sites, parse guard), `models/tapin_subscription.py` (`gps_sites` usage), `models/hr_employee.py` (vacate resets method), `views/nfc_card_views.xml`, `i18n/ar.po` (+ `.pot` if present).
- Tests: create `tests/test_gps_sites.py`; modify `tests/__init__.py`, `test_cards.py`, `test_limits.py`, `test_seats.py`.

**TapIn360-Master / tapin_master**
- Modify `models/tapin_tenant.py` (`usage_gps_sites`), `models/tapin_card.py` (limit), `views/tapin_tenant_views.xml`, `views/portal_templates.xml`, `i18n/ar.po`, `i18n/tapin_master.pot`.
- Tests: modify `tests/test_cards.py`.

**TapIn360-App-checkin**
- Modify `lib/core/api/api_models.dart` (`CheckinMethod`, `Site`, settings parsing), `lib/core/api/error_codes.dart`.
- Modify `lib/core/session/session.dart`, `lib/core/storage/session_store.dart`, `lib/core/session/session_controller.dart`, `lib/app/providers.dart`.
- Create `lib/core/location/site_status.dart`.
- Modify `lib/core/tap/punch_body.dart`, `lib/core/tap/tap_service.dart`, `lib/core/tap/tap_outcome.dart`.
- Modify `lib/features/home/home_state.dart`, `home_controller.dart`, `home_actions.dart`, `home_screen.dart`, `home_view.dart`, `widgets/tap_panel.dart`, `widgets/home_banners.dart`; create `widgets/site_status_line.dart`.
- Modify `lib/features/result/result_overlay.dart`, `assets/translations/{en,ar}.json`.
- Tests: create `test/core/location/site_status_test.dart`, `test/core/api/api_models_test.dart`; modify `test/core/tap/tap_service_test.dart`, `test/features/home/home_view_test.dart`, session store / controller tests, every `HomeActions` fake.

---

## 3. Interpretations made while planning (flag to the owner, do not silently change)

1. **Nearest in-range site wins** (server and app): when the nearest site does not hold the phone but a farther, larger site does, the larger one is used. `out_of_range` names the nearest site overall.
2. A `card_required` row stores no `method`. A `card_or_gps` `out_of_range` row stores the nearest site in `card_id` (like a card tap stores its card).
3. The "Outside sites · …" location text is stored in the request language (like the punch `message` today).
4. A UID that normalises to nothing (`" : "`) is `unknown_card`; it must never match a GPS-only site.
5. Existing NFC attendances and punches are back-filled with method `card` (module 1.1 migration).
6. In a TapIn360-managed database HR may create, edit, archive, restore and delete **GPS-only** sites; duplicating a **card** site stays refused (it would add a location behind TapIn360's back).
7. Vacating a seat resets its check-in method to `card`.
8. Dashboard: a **Method** filter and column, and an **Outside sites** entry in the Location filter.
9. App: in manual mode the two buttons check in / out directly (no "select then tap"); iPhone keeps **Scan card** only in automatic mode; three extra Home texts (`gps_title`, `gps_detail`, `gps_detail_photo`) and result texts for button check-ins and the two new reasons.

---

# Part O — Odoo (Agent O)

### Task O1: Sites — optional card UID, site type, GPS-only constraint, "Sites" labels

**Files:**
- Modify: `TapIn360-Client/nfc_attendance/models/nfc_card.py`
- Modify: `TapIn360-Client/nfc_attendance/views/nfc_card_views.xml`, `views/menus.xml`
- Create: `TapIn360-Client/nfc_attendance/tests/test_checkin_methods.py`; modify `tests/__init__.py`

- [ ] **Step 1: Write the failing tests** — create `tests/test_checkin_methods.py` and add `from . import test_checkin_methods` to `tests/__init__.py`:

```python
from datetime import timedelta

from odoo.exceptions import AccessError, ValidationError
from odoo.tests import TransactionCase, new_test_user, tagged

from odoo.addons.nfc_attendance.models.nfc_card import normalize_card_uid

from .common import CARD_LAT, CARD_LNG, NfcApiCase

ARABIC = r'[\u0600-\u06FF]'


class SiteMixin:

    def gps_site(self, name='Yard', lat=CARD_LAT, lng=CARD_LNG, **vals):
        return self.env['nfc.attendance.card'].create(
            dict({'name': name, 'latitude': lat, 'longitude': lng, 'radius_m': 100}, **vals))


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestSites(SiteMixin, NfcApiCase):
    """A site is a wall card (card_uid) or a GPS-only site (no card_uid, map point required)."""

    def test_gps_only_site(self):
        site = self.gps_site()
        self.assertFalse(site.card_uid)
        self.assertEqual(site.site_type, 'gps')
        self.assertEqual(self.card.site_type, 'card')
        self.gps_site(name='Second Yard')          # no UNIQUE(card_uid) clash between UID-less sites
        site.write({'card_uid': ''})               # '' is stored as "no UID"
        self.assertFalse(site.card_uid)
        site.action_archive()
        site.action_unarchive()

    def test_gps_only_site_needs_a_map_point(self):
        with self.assertRaisesRegex(ValidationError, 'GPS-only site'):
            self.gps_site(lat=0.0, lng=0.0)
        site = self.gps_site()
        with self.assertRaisesRegex(ValidationError, 'GPS-only site'):
            site.write({'latitude': 0.0, 'longitude': 0.0})
        # a card site may still be registered without one (its taps get site_not_ready)
        self.env['nfc.attendance.card'].create({'name': 'Door', 'card_uid': '04C0FFEE0002'})

    def test_card_uid_still_validated(self):
        with self.assertRaisesRegex(ValidationError, 'hexadecimal'):
            self.gps_site(card_uid='XYZ')

    def test_normalize_card_uid(self):
        self.assertEqual(normalize_card_uid('04:db:8f'), '04DB8F')
        self.assertIs(normalize_card_uid(''), False)
        self.assertIs(normalize_card_uid(None), False)
        self.assertIs(normalize_card_uid(' : '), False)
```

- [ ] **Step 2: Run, expect failures** (`card_uid` required, no `site_type`): `-u nfc_attendance --test-tags /nfc_attendance:TestSites` → FAIL.

- [ ] **Step 3: Implement `models/nfc_card.py`** — replace `normalize_card_uid`, the class header fields `_description`, `card_uid`, `radius_m` help, and the two constraints; add `site_type`:

```python
def normalize_card_uid(value):
    """'04:db:8f:e2:3b:15:90' -> '04DB8FE23B1590' (uppercase hex, no separators).

    Empty (or separators only) -> False, never '': GPS-only sites have no UID, and PostgreSQL
    allows many NULLs under UNIQUE(card_uid) but only one ''."""
    return UID_SEPARATORS.sub('', value or '').upper() or False


class NfcAttendanceCard(models.Model):
    """A site: a wall NFC card (card_uid set) or a GPS-only site (no card_uid). One map point and
    one radius, used by card taps and by the app's Check in button alike."""
    _name = 'nfc.attendance.card'
    _description = "Site"
    _order = 'name, id'
    _check_company_auto = True

    name = fields.Char(string="Site", required=True, help="Shown to the employee after each tap.")
    card_uid = fields.Char(
        string="Card UID", copy=False,
        help="Chip UID in hexadecimal, e.g. 04DB8FE23B1590. Separators and lowercase are normalised. "
             "Empty: a GPS-only site, where employees check in with the app's button inside the radius.")
    site_type = fields.Selection(
        [('card', "Card"), ('gps', "GPS only")], string="Site Type",
        compute='_compute_site_type', store=True)
    # (latitude, longitude, location_state unchanged)
    radius_m = fields.Integer(
        string="Radius (m)", default=100, required=True,
        help="Card taps and button check-ins farther than this from the site (plus up to 50 m of GPS "
             "accuracy) are rejected.")
    # (company_id, active, note, SQL constraints, create, write, _compute_location_state,
    #  _nfc_has_location, _check_coordinates unchanged)

    @api.depends('card_uid')
    def _compute_site_type(self):
        for site in self:
            site.site_type = 'card' if site.card_uid else 'gps'

    @api.constrains('card_uid')
    def _check_card_uid(self):
        for card in self:
            if card.card_uid and not UID_HEX.fullmatch(card.card_uid):
                raise ValidationError(self.env._(
                    "The card UID must be hexadecimal (0-9, A-F), e.g. 04DB8FE23B1590."))

    @api.constrains('card_uid', 'latitude', 'longitude')
    def _check_gps_site_location(self):
        for site in self:
            if not site.card_uid and not site._nfc_has_location():
                raise ValidationError(self.env._(
                    "A GPS-only site needs its latitude and longitude: employees check in inside its radius."))
```

- [ ] **Step 4: Views and menu.** In `views/nfc_card_views.xml`:
  - list: `string="Sites"`; add `<field name="site_type" widget="badge" decoration-info="site_type == 'gps'"/>` after `name`.
  - form: `string="Site"`; in group `card` add `<field name="site_type"/>` after `card_uid`.
  - search: `string="Sites"`; before the `location_missing` filter add
    ```xml
    <filter name="card_sites" string="Card sites" domain="[('site_type', '=', 'card')]"/>
    <filter name="gps_sites" string="GPS-only sites" domain="[('site_type', '=', 'gps')]"/>
    <separator/>
    ```
  - action: `name` "Sites"; help:
    ```xml
    <p class="o_view_nocontent_smiling_face">Add a site</p>
    <p>A site is a place where employees check in: a wall NFC card (its chip UID), or a GPS-only site without a card. Each site has a map point and a radius.</p>
    ```
  In `views/menus.xml`: `menu_nfc_attendance_card` `name="Sites"`; in the header comment "NFC Setup (Sites, NFC Phones)".

- [ ] **Step 5: Run `TestSites` and the whole `/nfc_attendance` suite** → PASS (existing tests unaffected: every existing card has a UID).

### Task O2: Employee check-in method

**Files:** Modify `nfc_attendance/models/hr_employee.py`, `nfc_attendance/views/hr_employee_views.xml`; test in `tests/test_checkin_methods.py`.

- [ ] **Step 1: Failing test** (append to `tests/test_checkin_methods.py`):

```python
@tagged('post_install', '-at_install', 'nfc_attendance')
class TestCheckinMethodField(TransactionCase):

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.officer = new_test_user(
            cls.env, 'nfc_m_off', groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_user')
        cls.restricted = new_test_user(
            cls.env, 'nfc_m_rst', groups='base.group_user,hr.group_hr_user,hr_attendance.group_hr_attendance_officer')
        cls.managed = cls.env['hr.employee'].create({'name': 'Managed', 'attendance_manager_id': cls.restricted.id})
        cls.unmanaged = cls.env['hr.employee'].create({'name': 'Unmanaged'})

    def test_default_is_card(self):
        self.assertEqual(self.unmanaged.nfc_checkin_method, 'card')

    def test_who_may_change_it(self):
        """Same rule as Unlock: every attendance officer; a restricted officer only for his employees."""
        self.unmanaged.with_user(self.officer).nfc_checkin_method = 'anywhere'
        self.managed.with_user(self.restricted).nfc_checkin_method = 'card_or_gps'
        with self.assertRaisesRegex(AccessError, 'check-in method'):
            self.unmanaged.with_user(self.restricted).nfc_checkin_method = 'card'
        self.assertEqual((self.unmanaged.nfc_checkin_method, self.managed.nfc_checkin_method),
                         ('anywhere', 'card_or_gps'))
```

- [ ] **Step 2: Run → FAIL** (no field).

- [ ] **Step 3: Implement `models/hr_employee.py`:**

```python
CHECKIN_METHODS = [
    ('card', "Card"),
    ('card_or_gps', "Card or GPS"),
    ('anywhere', "Anywhere"),
]

class HrEmployee(models.Model):
    _inherit = 'hr.employee'
    # ... existing fields ...
    nfc_checkin_method = fields.Selection(
        CHECKIN_METHODS, string="Check-in Method", required=True, default='card',
        groups=NFC_OFFICER, prefetch='nfc_login',
        help="Card: tap a site's NFC card. Card or GPS: also the app's Check in button inside any site's "
             "radius. Anywhere: the button works everywhere; the location is recorded.")

    def write(self, vals):
        if 'nfc_checkin_method' in vals and not self.env.su:
            self._nfc_check_officer(self.env._("Only attendance officers can change the check-in method."))
        return super().write(vals)

    def _nfc_check_officer(self, message=None):
        """All attendance officers may unlock; restricted officers only their own employees."""
        if self.env.su or self.env.user.has_group('hr_attendance.group_hr_attendance_user'):
            return
        if self.env.user.has_group(NFC_OFFICER) and all(
                employee.sudo().attendance_manager_id == self.env.user for employee in self):
            return
        raise AccessError(message or self.env._("Only attendance officers can unlock the NFC app login."))
```

- [ ] **Step 4: Views.** In `views/hr_employee_views.xml`, inside page `nfc_app`, first `<group>`, before `<group name="nfc_lock" ...>`:

```xml
<group name="nfc_checkin" string="Check-in">
    <field name="nfc_checkin_method" widget="radio"/>
</group>
```

and a new record (employee list, mass edit is already on in `hr.view_employee_tree`):

```xml
<record id="hr_employee_view_list_nfc_attendance" model="ir.ui.view">
    <field name="name">hr.employee.list.nfc.attendance</field>
    <field name="model">hr.employee</field>
    <field name="inherit_id" ref="hr.view_employee_tree"/>
    <field name="arch" type="xml">
        <field name="work_email" position="after">
            <field name="nfc_checkin_method" optional="show" groups="hr_attendance.group_hr_attendance_officer"/>
        </field>
    </field>
</record>
```

- [ ] **Step 5: Run → PASS**, plus `test_access.py` (unlock still says "unlock").

### Task O3: Method on punches and attendances, "Site" labels, back-fill migration

**Files:** Modify `models/nfc_punch.py`, `models/hr_attendance.py`, `views/nfc_punch_views.xml`, `views/hr_attendance_views.xml`, `__manifest__.py`; create `migrations/1.1/post-migrate.py`.

- [ ] **Step 1: `models/nfc_punch.py`:**

```python
REJECT_CODES = [
    # ... existing 16 codes unchanged ...
    ('card_required', 'Card required'),
    ('no_sites', 'No sites'),
]
# The method the server applied: card = a card tap; gps / anywhere = the app's Check in button.
PUNCH_METHODS = [
    ('card', "Card"),
    ('gps', "GPS"),
    ('anywhere', "Anywhere"),
]
# in the model:
    card_id = fields.Many2one('nfc.attendance.card', string="Site", index=True, ondelete='set null')
    method = fields.Selection(PUNCH_METHODS, index=True,
                              help="Card: a card tap. GPS / Anywhere: the app's Check in button.")
```

- [ ] **Step 2: `models/hr_attendance.py`:**

```python
from .nfc_punch import PUNCH_METHODS
# ...
    in_nfc_card_id = fields.Many2one(
        'nfc.attendance.card', string="Check-In Site", readonly=True, index='btree_not_null', ondelete='restrict')
    out_nfc_card_id = fields.Many2one(
        'nfc.attendance.card', string="Check-Out Site", readonly=True, index='btree_not_null', ondelete='restrict')
    in_nfc_method = fields.Selection(PUNCH_METHODS, string="Check-In Method", readonly=True)
    out_nfc_method = fields.Selection(PUNCH_METHODS, string="Check-Out Method", readonly=True)
```

- [ ] **Step 3: Views.**
  - `nfc_punch_views.xml`: list — `<field name="method" optional="show"/>` after `card_id`; form — `<field name="method"/>` after `card_uid`; search — `<filter name="group_method" string="Method" context="{'group_by': 'method'}"/>` after `group_card`; rename the `group_card` filter string to "Site".
  - `hr_attendance_views.xml` form: `<field name="in_nfc_method" invisible="in_mode != 'nfc'"/>` after `in_nfc_card_id`, `<field name="out_nfc_method" invisible="out_mode != 'nfc'"/>` after `out_nfc_card_id`. New list inheritance:
    ```xml
    <record id="hr_attendance_view_list_nfc_attendance" model="ir.ui.view">
        <field name="name">hr.attendance.list.nfc.attendance</field>
        <field name="model">hr.attendance</field>
        <field name="inherit_id" ref="hr_attendance.view_attendance_tree"/>
        <field name="arch" type="xml">
            <field name="out_mode" position="after">
                <field name="in_nfc_method" optional="show"/>
                <field name="out_nfc_method" optional="show"/>
            </field>
        </field>
    </record>
    ```

- [ ] **Step 4: Migration.** `__manifest__.py` `'version': '1.1'`. Create `migrations/1.1/post-migrate.py`:

```python
def migrate(cr, version):
    """Check-in methods: everything the app recorded before 1.1 was a card tap."""
    cr.execute("UPDATE hr_attendance SET in_nfc_method = 'card' WHERE in_mode = 'nfc' AND in_nfc_method IS NULL")
    cr.execute("UPDATE hr_attendance SET out_nfc_method = 'card' WHERE out_mode = 'nfc' AND out_nfc_method IS NULL")
    cr.execute("UPDATE nfc_attendance_punch SET method = 'card' WHERE card_uid IS NOT NULL AND method IS NULL")
```

(`hr_employee.nfc_checkin_method` needs no script: Odoo fills a new required column with its default.)

- [ ] **Step 5: Run the module suite → PASS.** (Behaviour arrives in O4; this task only adds columns.)

### Task O4: API — settings with method and sites, button check-in

**Files:** Modify `nfc_attendance/models/nfc_api.py`; tests in `tests/test_checkin_methods.py`; adjust `test_login.py`, `test_status_logout.py`, `test_punch.py`.

- [ ] **Step 1: Failing tests** (append):

```python
@tagged('post_install', '-at_install', 'nfc_attendance')
class TestCheckinSettings(SiteMixin, NfcApiCase):

    def test_card_employee_gets_no_sites(self):
        settings = self.login().json()['settings']
        self.assertEqual(settings, {'punch_mode': 'auto', 'photo_required': True,
                                    'checkin_method': 'card', 'sites': []})

    def test_button_employee_gets_the_company_sites(self):
        yard = self.gps_site('Yard', *self.point_north(500), radius_m=300)
        self.env['nfc.attendance.card'].create({'name': 'No Point Yet', 'card_uid': '04C0FFEE0003'})   # no point
        self.gps_site('Old Yard').action_archive()                                                  # archived
        other = self.env['res.company'].create({'name': 'Other Co'})
        self.gps_site('Other Co Yard', company_id=other.id)                                         # other company
        self.employee.nfc_checkin_method = 'card_or_gps'
        response = self.login()
        settings = response.json()['settings']
        self.assertEqual(settings['checkin_method'], 'card_or_gps')
        self.assertEqual(settings['sites'], [
            {'id': self.card.id, 'name': 'Head Office', 'lat': CARD_LAT, 'lng': CARD_LNG, 'radius_m': 100},
            {'id': yard.id, 'name': 'Yard', 'lat': yard.latitude, 'lng': yard.longitude, 'radius_m': 300},
        ])
        status = self.api('GET', 'status', token=response.json()['token']).json()
        self.assertEqual(status['settings'], settings)


@tagged('post_install', '-at_install', 'nfc_attendance')
class TestButtonCheckIn(SiteMixin, NfcApiCase):
    """POST /punch without card_uid: the employee's check-in method decides."""

    def setUp(self):
        super().setUp()
        self.token = self.get_token()

    def press(self, lang='en', distance=None, **overrides):
        """A button check-in; `distance`: metres due north of Head Office (no accuracy allowance)."""
        if distance is not None:
            lat, lng = self.point_north(distance)
            overrides['location'] = {'lat': lat, 'lng': lng, 'accuracy_m': None}
        return self.punch(self.token, lang=lang, card_uid=None, **overrides)

    def test_card_method_needs_the_card(self):
        error = self.assertError(self.press(), 422, 'card_required')
        self.assertEqual(error['message'], "Your check-in method is the NFC card. Tap the card or ask HR.")
        payload = self.payload()
        del payload['card_uid']                      # absent = null
        self.assertError(self.api('POST', 'punch', payload, token=self.token), 422, 'card_required')
        error = self.assertError(self.press(lang='ar'), 422, 'card_required')
        self.assertRegex(error['message'], ARABIC)
        self.assertEqual(self.punches().mapped('reject_code'), ['card_required'] * 3)
        self.assertEqual(self.punches().mapped('method'), [False] * 3)
        self.assertFalse(self.attendances())

    def test_photo_check_comes_first(self):
        self.assertError(self.press(photo=None), 422, 'photo_required')

    def test_card_or_gps_inside(self):
        self.employee.nfc_checkin_method = 'card_or_gps'
        response = self.press(distance=80)
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(body['site'], 'Head Office')
        self.assertRegex(body['message'], r'^Checked in at \d\d:\d\d — Head Office$')
        self.assertRecordValues(self.attendances(), [{
            'in_mode': 'nfc', 'in_nfc_method': 'gps', 'in_nfc_card_id': self.card.id, 'in_location': 'Head Office'}])
        punch = self.punches()
        self.assertRecordValues(punch, [{'method': 'gps', 'card_id': self.card.id, 'card_uid': False,
                                         'result': 'check_in'}])
        self.assertAlmostEqual(punch.distance_m, 80, places=0)

    def test_card_or_gps_outside_and_no_sites(self):
        self.employee.nfc_checkin_method = 'card_or_gps'
        error = self.assertError(self.press(distance=1234.4), 422, 'out_of_range')
        self.assertEqual(error['message'], "You are 1.23 km (1,234 m) from Head Office. Move closer to the site.")
        self.assertEqual(error['distance_m'], 1234)
        self.assertEqual(self.punches()[-1].card_id, self.card)
        self.card.action_archive()
        error = self.assertError(self.press(), 422, 'no_sites')
        self.assertEqual(error['message'], "Your company has no sites set up yet. Ask HR.")
        error = self.assertError(self.press(lang='ar'), 422, 'no_sites')
        self.assertRegex(error['message'], ARABIC)
        self.assertFalse(self.attendances())

    def test_location_checks_for_button_methods(self):
        for method in ('card_or_gps', 'anywhere'):
            with self.subTest(method=method):
                self.employee.nfc_checkin_method = method
                self.assertError(self.press(location=None), 422, 'location_required')
                self.assertError(self.press(location={'lat': CARD_LAT, 'lng': CARD_LNG, 'accuracy_m': 5,
                                                      'is_mocked': True}), 422, 'mock_location')

    def test_nearest_site_in_range_wins(self):
        self.employee.nfc_checkin_method = 'card_or_gps'
        self.company.nfc_min_gap_seconds = 0
        gate = self.gps_site('Gate', *self.point_north(40))
        # phone 50 m north: Head Office 50 m and Gate 10 m both hold it -> the nearer, Gate
        self.assertEqual(self.press(distance=50).json()['site'], 'Gate')
        gate.action_archive()
        # phone 600 m north: Kiosk 50 m away but radius 20 (out), Campus 300 m away radius 400 (in)
        self.gps_site('Kiosk', *self.point_north(650), radius_m=20)
        self.gps_site('Campus', *self.point_north(900), radius_m=400)
        self.assertEqual(self.press(distance=600).json()['site'], 'Campus')

    def test_anywhere_inside_and_outside(self):
        self.employee.nfc_checkin_method = 'anywhere'
        self.company.nfc_min_gap_seconds = 0
        self.assertEqual(self.press(distance=30).json()['site'], 'Head Office')
        self.assertRecordValues(self.attendances(), [{
            'in_nfc_method': 'anywhere', 'in_nfc_card_id': self.card.id, 'in_location': 'Head Office'}])
        response = self.press(distance=1234.4)
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(body['site'], 'Outside sites')
        self.assertRegex(body['message'], r'^Checked out at \d\d:\d\d — Outside sites$')
        self.assertRecordValues(self.attendances(), [{
            'out_nfc_method': 'anywhere', 'out_nfc_card_id': False,
            'out_location': 'Outside sites · 1.23 km (1,234 m) from Head Office'}])
        self.assertRecordValues(self.punches()[-1], [{'method': 'anywhere', 'card_id': False}])
        response = self.press(distance=1234.4, lang='ar')          # an outside check-in, in Arabic
        self.assertRegex(response.json()['site'], ARABIC)
        attendance = self.attendances()[-1]
        self.assertRegex(attendance.in_location, ARABIC)
        self.assertEqual(self.api('GET', 'status', token=self.token).json()['site'], attendance.in_location)

    def test_anywhere_without_any_site(self):
        self.employee.nfc_checkin_method = 'anywhere'
        self.card.action_archive()
        response = self.press(distance=5000)
        self.assertEqual(response.json()['site'], 'Outside sites')
        self.assertEqual(self.attendances().in_location, 'Outside sites')
        self.assertFalse(self.punches().distance_m)

    def test_card_tap_unchanged_for_every_method(self):
        self.company.nfc_min_gap_seconds = 0
        for method in ('card', 'card_or_gps', 'anywhere'):
            with self.subTest(method=method):
                self.employee.nfc_checkin_method = method
                response = self.punch(self.token)
                self.assertEqual(response.status_code, 200, response.text)
                self.assertEqual(self.punches()[-1].method, 'card')
        self.assertEqual(self.attendances().mapped('in_nfc_method'), ['card', 'card'])

    def test_separator_only_uid_never_matches_a_gps_site(self):
        self.gps_site('Yard')
        self.assertError(self.punch(self.token, card_uid=' : '), 422, 'unknown_card')

    def test_offline_button_check_in(self):
        self.employee.nfc_checkin_method = 'card_or_gps'
        pressed = self.now_utc() - timedelta(hours=2)
        response = self.press(tapped_at=pressed, offline=True)
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(self.attendances().check_in, pressed)
        self.assertTrue(self.attendances().nfc_offline)

    def test_manual_mode_and_already_checked_in(self):
        self.employee.nfc_checkin_method = 'anywhere'
        self.company.nfc_punch_mode = 'manual'
        self.assertError(self.press(action='check_out'), 422, 'not_checked_in')
        self.assertEqual(self.press(action='check_in').json()['result'], 'check_in')
        self.attendances().check_in = self.now_utc() - timedelta(hours=1)
        self.assertError(self.press(action='check_in'), 422, 'already_checked_in')
        self.assertEqual(self.press(action='check_out').json()['result'], 'check_out')

    def test_bad_card_uid_values(self):
        for value in ('', '   ', 42, ['04DB']):
            with self.subTest(value=value):
                self.assertError(self.punch(self.token, card_uid=value), 400, 'bad_request')
```

Existing tests to update in the same step (behaviour change, not regressions):
- `test_login.py` `test_login_success` / `test_login_manual_mode_setting` and `test_status_logout.py` `test_status_checked_out`: expected `settings` gain `'checkin_method': 'card', 'sites': []`.
- `test_punch.py` `test_bad_request`: replace the case `self.payload(card_uid=None)` (now a valid button check-in) with `self.payload(card_uid='')`.

- [ ] **Step 2: Run → FAIL.**

- [ ] **Step 3: Implement `models/nfc_api.py`.**

Replace the static `_nfc_settings(company)` with:

```python
    def _nfc_settings(self, employee):
        """`settings` of /login and /status. ``sites`` (never card UIDs) only for a button method."""
        company = employee.company_id
        method = employee.nfc_checkin_method
        return {
            'punch_mode': company.nfc_punch_mode,
            'photo_required': company.nfc_photo_required,
            'checkin_method': method,
            'sites': [] if method == 'card' else [{
                'id': site.id,
                'name': site.name,
                'lat': site.latitude,
                'lng': site.longitude,
                'radius_m': site.radius_m,
            } for site in self._nfc_sites(company)],
        }

    def _nfc_sites(self, company):
        """Active sites of the company with a map point (cards and GPS-only sites)."""
        return self.env['nfc.attendance.card'].search(
            [('company_id', '=', company.id), ('location_state', '=', 'ready')], order='name, id')
```

Callers: `_nfc_login` → `'settings': self._nfc_settings(employee)`; `_nfc_status` → `'settings': self._nfc_settings(employee)`.

In `_nfc_parse_punch`, replace the `card_uid` block:

```python
        card_uid = payload.get('card_uid')
        if card_uid is not None and (
                not isinstance(card_uid, str) or not card_uid.strip() or len(card_uid) > TEXT_LIMIT):
            return "card_uid must be a non-empty string, or absent / null for a button check-in"
        vals['card_uid'] = card_uid or False
```

(the returned dict keeps `'card_uid': card_uid`, i.e. `None` for a button check-in).

In `_nfc_punch`, replace steps 3–5 (from `# 3. card of the employee's company` to the end of the `out_of_range` block) with:

```python
        # 3–5. where: the card tapped (card_uid sent), or the nearest site for a button check-in
        if tap['card_uid'] is None:
            place, error = self._nfc_button_place(employee, tap, vals)
        else:
            place, error = self._nfc_card_place(company, tap, vals)
        if error:
            return self._nfc_reject(vals, *error)
```

In step 9 use `place['label']` instead of `card.name` (both messages and `body['site']`), and `record()` calls `self._nfc_record(employee, result, event, place, tap, attendance)`.

New helpers (after `_nfc_already_checked_in`):

```python
    def _nfc_location_error(self, tap):
        """Location sent and not mocked (card taps and button check-ins)."""
        if tap['lat'] is None or tap['lng'] is None:
            return self._nfc_error(
                422, 'location_required', self.env._("Location is required. Turn on location and try again."))
        if tap['is_mocked']:
            return self._nfc_error(
                422, 'mock_location', self.env._("Fake GPS detected. Turn off mock location apps and try again."))
        return None

    def _nfc_distance_text(self, distance):
        # Both units, e.g. "1.23 km (1,234 m)" / "0.12 km (120 m)" (Arabic: "كم" / "م").
        return self.env._("%(km)s km (%(m)s m)", km=f"{distance / 1000:,.2f}", m=f"{round(distance):,}")

    @staticmethod
    def _nfc_in_range(site, distance, tap):
        return distance <= site.radius_m + min(tap['accuracy_m'] or 0.0, ACCURACY_CAP_M)

    def _nfc_card_place(self, company, tap, vals):
        """§7.3 steps 3–5 for a card tap, unchanged. Returns (place, None) or (None, error)."""
        vals['method'] = 'card'
        uid = normalize_card_uid(tap['card_uid'])
        Card = self.env['nfc.attendance.card']
        # A UID that normalises to nothing must not match the GPS-only sites (card_uid NULL).
        card = Card.search([('card_uid', '=', uid), ('company_id', '=', company.id)], limit=1) if uid else Card
        if not card:
            return None, self._nfc_error(422, 'unknown_card', self.env._("This card is not registered."))
        vals['card_id'] = card.id
        # A card registered without a GPS point (e.g. by TapIn before HR stood at the door).
        if not card._nfc_has_location():
            return None, self._nfc_error(
                422, 'site_not_ready', self.env._("This site's location isn't set yet. Ask HR to set it."))
        error = self._nfc_location_error(tap)
        if error:
            return None, error
        distance = haversine_m(card.latitude, card.longitude, tap['lat'], tap['lng'])
        vals['distance_m'] = distance
        if not self._nfc_in_range(card, distance, tap):
            return None, self._nfc_error(
                422, 'out_of_range',
                self.env._("You are %(distance)s from %(site)s. Move closer to the card.",
                           distance=self._nfc_distance_text(distance), site=card.name),
                distance_m=round(distance))
        return {'site': card, 'label': card.name, 'location': card.name, 'method': 'card'}, None

    def _nfc_button_place(self, employee, tap, vals):
        """Button check-in (no card_uid). Card → card_required. Otherwise the nearest site whose radius
        (plus up to 50 m of accuracy) holds the phone; none: Card or GPS → no_sites / out_of_range,
        Anywhere → "Outside sites" with the distance to the nearest site.
        Returns (place, None) or (None, error)."""
        method = employee.nfc_checkin_method
        if method == 'card':
            return None, self._nfc_error(
                422, 'card_required', self.env._("Your check-in method is the NFC card. Tap the card or ask HR."))
        vals['method'] = 'gps' if method == 'card_or_gps' else 'anywhere'
        error = self._nfc_location_error(tap)
        if error:
            return None, error
        sites = self._nfc_sites(employee.company_id)
        if not sites and method == 'card_or_gps':
            return None, self._nfc_error(
                422, 'no_sites', self.env._("Your company has no sites set up yet. Ask HR."))
        by_distance = sorted(
            ((haversine_m(site.latitude, site.longitude, tap['lat'], tap['lng']), site) for site in sites),
            key=lambda pair: (pair[0], pair[1].id))
        for distance, site in by_distance:
            if self._nfc_in_range(site, distance, tap):
                vals.update(card_id=site.id, distance_m=distance)
                return {'site': site, 'label': site.name, 'location': site.name, 'method': vals['method']}, None
        outside = self.env._("Outside sites")
        if not by_distance:
            return {'site': sites, 'label': outside, 'location': outside, 'method': 'anywhere'}, None
        distance, nearest = by_distance[0]
        vals['distance_m'] = distance
        if method == 'card_or_gps':
            vals['card_id'] = nearest.id
            return None, self._nfc_error(
                422, 'out_of_range',
                self.env._("You are %(distance)s from %(site)s. Move closer to the site.",
                           distance=self._nfc_distance_text(distance), site=nearest.name),
                distance_m=round(distance))
        location = self.env._("Outside sites · %(distance)s from %(site)s",
                              distance=self._nfc_distance_text(distance), site=nearest.name)
        return {'site': sites.browse(), 'label': outside, 'location': location, 'method': 'anywhere'}, None
```

`_nfc_record(self, employee, result, event, place, tap, attendance)`: in the create dict use
`'in_location': place['location'], 'in_nfc_card_id': place['site'].id, 'in_nfc_method': place['method']`,
and in the write dict `'out_location': place['location'], 'out_nfc_card_id': place['site'].id, 'out_nfc_method': place['method']`
(`place['site'].id` is `False` for an empty recordset). Remove the now-unused inline distance code; keep `ACCURACY_CAP_M`.

- [ ] **Step 4: Run `/nfc_attendance` → PASS** (whole module: card taps must be byte-for-byte unchanged — `test_punch.py` is the regression net).

- [ ] **Step 5: Check `tapin_tenant/models/nfc_api.py`** — it does not override `_nfc_settings`; nothing to change. Confirm with `grep -rn _nfc_settings $CLIENT`.

### Task O5: Dashboard and exports — Method filter/column, "Outside sites"

**Files:** Modify `models/nfc_dashboard.py`, `report/attendance_dashboard_report.xml`, `static/src/dashboard/attendance_dashboard.js`, `.xml`, `static/tests/attendance_dashboard.test.js`; tests in `tests/test_dashboard.py`.

- [ ] **Step 1: Failing Python test** — add to `DashboardCase` in `tests/test_dashboard.py` (uses its fixtures and its `self.data(**filters)` helper):

```python
    def test_method_filter_and_outside_sites(self):
        march = dict(preset='custom', date_from='2026-03-01', date_to='2026-03-31')
        mixed = self.env['hr.attendance'].create({
            'employee_id': self.badr.id, 'check_in': utc(2026, 3, 3, 14, 0), 'check_out': utc(2026, 3, 3, 15, 0),
            'in_mode': 'nfc', 'out_mode': 'nfc',
            'in_nfc_method': 'gps', 'in_nfc_card_id': self.head_office.id,
            'out_nfc_method': 'anywhere', 'out_location': 'Outside sites · 1.23 km (1,234 m) from Dash Head Office'})
        self.amal_1.write({'in_nfc_method': 'card', 'out_nfc_method': 'card'})

        gps = self.data(method='gps', **march)
        self.assertEqual([row['id'] for row in gps['details']], [mixed.id])
        self.assertEqual(gps['details'][0]['method'], 'GPS / Anywhere')
        self.assertEqual(gps['details'][0]['location_in'], 'Dash Head Office')
        self.assertEqual(gps['details'][0]['location_out'], 'Outside sites')
        self.assertEqual(gps['labels']['method'], 'GPS')
        self.assertEqual(gps['kpis']['refused_taps'], 0)

        outside = self.data(card_id='outside', **march)
        self.assertEqual([row['id'] for row in outside['details']], [mixed.id])
        self.assertEqual(outside['filters']['card_id'], 'outside')
        self.assertEqual(outside['labels']['location'], 'Outside sites')

        self.assertEqual([row['id'] for row in self.data(method='card', **march)['details']], [self.amal_1.id])
        self.assertFalse(self.data(method='nonsense', **march)['filters']['method'])
        self.assertEqual(self.data(**march)['labels']['method'], 'All methods')
        self.assertEqual(self.data(**march)['options']['methods'],
                         [{'id': 'card', 'name': 'Card'}, {'id': 'gps', 'name': 'GPS'},
                          {'id': 'anywhere', 'name': 'Anywhere'}])
```

(If `self.data` does not return `options` — it calls `get_data`, which does — read `_get_filter_options()` directly instead. Update existing assertions that compare whole `filters` dicts or whole detail rows: they gain `method`.)

- [ ] **Step 2: Run → FAIL.**

- [ ] **Step 3: Implement `models/nfc_dashboard.py`:**

```python
METHODS = ('card', 'gps', 'anywhere')
OUTSIDE = 'outside'   # Location filter: Anywhere check-ins outside every site
```

- `_normalize_filters` return dict:
  ```python
  'card_id': OUTSIDE if filters.get('card_id') == OUTSIDE
             else self._to_record(filters.get('card_id'), 'nfc.attendance.card').id or False,
  'method': filters.get('method') if filters.get('method') in METHODS else False,
  ```
- New helper and domain changes:
  ```python
  @staticmethod
  def _either_side(side_domain):
      """The check-in or the check-out side matches, on the attendance or, for pieces split off by
      Odoo's time rules (they carry no site and no method), on its source attendance."""
      own = side_domain('in') | side_domain('out')
      return own | Domain('source_attendance_id', 'any', own)

  # _attendance_domain: replace the `if filters['card_id']:` block with
      if filters['card_id'] == OUTSIDE:
          domain &= self._either_side(lambda side: Domain(f'{side}_nfc_method', '=', 'anywhere')
                                      & Domain(f'{side}_nfc_card_id', '=', False))
      elif filters['card_id']:
          ...  # existing OR of the four card leaves, unchanged
      if filters['method']:
          domain &= self._either_side(lambda side: Domain(f'{side}_nfc_method', '=', filters['method']))

  # _refused_domain: replace the card block with
      if filters['card_id'] == OUTSIDE:
          domain &= Domain('method', '=', 'anywhere') & Domain('card_id', '=', False)
      elif filters['card_id']:
          domain &= Domain('card_id', '=', filters['card_id'])
      if filters['method']:
          domain &= Domain('method', '=', filters['method'])
  ```
- `_filter_labels`:
  ```python
  'location': self.env._("Outside sites") if filters['card_id'] == OUTSIDE
              else name('nfc.attendance.card', filters['card_id'], self.env._("All locations")),
  'method': self._method_labels().get(filters['method']) or self.env._("All methods"),
  ```
  with
  ```python
  def _method_labels(self):
      return dict(self.env['nfc.attendance.punch']._fields['method']._description_selection(self.env))
  ```
- `_get_filter_options` adds `'methods': [{'id': key, 'name': label} for key, label in self._method_labels().items()]`.
- Detail rows (inside the loop; `labels = self._method_labels()` once before it):
  ```python
  source = attendance.source_attendance_id
  in_method = attendance.in_nfc_method or source.in_nfc_method
  out_method = attendance.out_nfc_method or source.out_nfc_method
  ...
  'location_in': self._site_label(attendance.in_nfc_card_id or source.in_nfc_card_id, in_method),
  'location_out': self._site_label(attendance.out_nfc_card_id or source.out_nfc_card_id, out_method),
  'method': ' / '.join(dict.fromkeys(labels[m] for m in (in_method, out_method) if m)),
  ```
  with
  ```python
  def _site_label(self, site, method):
      return site.name or (self.env._("Outside sites") if method == 'anywhere' else '')
  ```
- Excel (`_get_xlsx`): in `filter_header` add `(_("Method"), data['labels']['method'])` after the Location row; in the details columns add `(_("Method"), 'method', cell, 16)` after "Location out".
- PDF (`report/attendance_dashboard_report.xml`): after the Location filter span add
  `<span class="o_nfc_dash_filter"><strong>Method:</strong>&#160;<span t-out="dashboard['labels']['method']"/></span>`;
  `<th>Method</th>` after "Location out" and `<td t-out="row['method']"/>` after `row['location_out']`.

- [ ] **Step 4: OWL client.** `attendance_dashboard.js`:
  ```js
  export const OUTSIDE = "outside";
  const EMPTY_FILTERS = Object.freeze({ /* ...existing... */ card_id: false, method: false });
  // options getter default:
  return this.data?.options || { departments: [], employees: [], cards: [], methods: [] };
  // handlers:
  onLocation(ev) {
      const value = ev.target.value;
      this.setFilters({ card_id: value === OUTSIDE ? OUTSIDE : parseInt(value, 10) || false });
  }
  onMethod(ev) {
      this.setFilters({ method: ev.target.value || false });
  }
  ```
  `attendance_dashboard.xml`: the Location select uses `t-on-change="(ev) => this.onLocation(ev)"` and gets, after the cards loop,
  `<option value="outside" t-att-selected="this.state.filters.card_id === 'outside'">Outside sites</option>`;
  a Method select after the Location label:
  ```xml
  <label class="o_nfc_dash_field">
      <span class="o_nfc_dash_field_label">Method</span>
      <select class="form-select form-select-sm o_nfc_dash_method" t-on-change="(ev) => this.onMethod(ev)">
          <option value="" t-att-selected="!this.state.filters.method">All methods</option>
          <t t-foreach="this.options.methods" t-as="method" t-key="method.id">
              <option t-att-value="method.id" t-att-selected="this.state.filters.method === method.id"
                      t-out="method.name"/>
          </t>
      </select>
  </label>
  ```
  details table: `<th>Method</th>` after "Location out", `<td t-out="row.method"/>` after `row.location_out`.

- [ ] **Step 5: HOOT test.** In `static/tests/attendance_dashboard.test.js`: `OPTIONS.methods = [{id: "card", name: "Card"}, {id: "gps", name: "GPS"}, {id: "anywhere", name: "Anywhere"}]`; `dashboardData` resolves `method: filters.method || false`; detail rows get `method: "Card"`. Update the location option count (`toHaveCount(3)` → 4). Add, mirroring the "filters reload the data" test:
  ```js
  test("method filter and Outside sites reach get_data", async () => {
      onRpc("nfc.attendance.dashboard", "get_data", ({ args }) => {
          expect.step(`c=${args[0].card_id} m=${args[0].method}`);
          return dashboardData(args[0]);
      });
      await openDashboard();
      await contains(".o_nfc_dash_method").select("gps");
      await contains(".o_nfc_dash_location").select("outside");
      expect.verifySteps(["c=false m=false", "c=false m=gps", "c=outside m=gps"]);
      expect(queryAllTexts(".o_nfc_dash_details thead th")).toInclude("Method");
  });
  ```
  Run HOOT (needs `websocket-client`, not in venv20 — do not install into venv20):
  ```bash
  $PY -m pip install --target $SCRATCH/wsclient websocket-client
  PYTHONPATH=$SCRATCH/wsclient $PY $ODOO/odoo-bin --addons-path=$ADDONS -d tapin_b_nfc -u nfc_attendance \
    --test-enable --test-tags /nfc_attendance:TestDashboardHoot --stop-after-init --http-port=8071
  ```
  (Chrome: `/Applications/Google Chrome.app`.) If the runner cannot start Chrome, report it — do not skip silently.

- [ ] **Step 6: Run `/nfc_attendance` → PASS** (dashboard, export and HOOT tests).

### Task O6: tapin_tenant — GPS-only sites in a managed database, sync, usage, vacate

**Files:** Modify `tapin_tenant/models/nfc_card.py`, `models/tapin_master_api.py`, `models/tapin_subscription.py`, `models/hr_employee.py`, `views/nfc_card_views.xml`; create `tests/test_gps_sites.py`; modify `tests/__init__.py`, `test_cards.py`, `test_limits.py`, `test_seats.py`.

- [ ] **Step 1: Failing tests** — `tests/test_gps_sites.py` (+ import in `tests/__init__.py`):

```python
from odoo.exceptions import UserError, ValidationError
from odoo.tests import TransactionCase, new_test_user, tagged

from .common import TapinSubscriptionMixin, synced_cards

REFUSED = "registered by TapIn360"


@tagged('post_install', '-at_install', 'tapin_tenant')
class TestGpsSites(TapinSubscriptionMixin, TransactionCase):
    """GPS-only sites (no card UID) are HR's own; card sites stay TapIn360's."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.subscription = cls.tapin_configure(max_locations=3)
        cls.client_admin = new_test_user(
            cls.env, 'tapin_gps_admin', groups='base.group_user,tapin_tenant.group_tapin_client_admin')
        cls.officer = new_test_user(
            cls.env, 'tapin_gps_officer', groups='base.group_user,hr_attendance.group_hr_attendance_user')
        card = synced_cards(cls.env).create({'name': 'Head Office', 'card_uid': '04DB8FE23B1590',
                                             'latitude': 29.341204, 'longitude': 48.009902})
        cls.card = cls.env['nfc.attendance.card'].browse(card.id)

    def gps_site(self, user, name='Yard'):
        return self.env(user=user)['nfc.attendance.card'].create(
            {'name': name, 'latitude': 29.35, 'longitude': 48.01, 'radius_m': 300})

    def test_hr_manages_gps_only_sites(self):
        for user in (self.officer, self.client_admin):
            with self.subTest(user=user.login):
                site = self.gps_site(user, f'Yard {user.login}')
                site.write({'name': f'Yard {user.login} 2', 'radius_m': 500})
                site.action_archive()
                site.action_unarchive()
                site.action_archive()                     # frees the location for the next user
        site = self.gps_site(self.client_admin, 'To delete')
        site.unlink()

    def test_card_registration_still_refused(self):
        admin = self.env(user=self.client_admin)
        with self.assertRaisesRegex(UserError, REFUSED):
            admin['nfc.attendance.card'].create(
                {'name': 'New Card', 'card_uid': '04AA01', 'latitude': 29.3, 'longitude': 48.0})
        site = self.gps_site(self.client_admin)
        with self.assertRaisesRegex(UserError, REFUSED):
            site.write({'card_uid': '04AA02'})            # a GPS-only site cannot become a card
        card = self.card.with_env(admin)
        with self.assertRaisesRegex(UserError, REFUSED):
            card.write({'card_uid': False})               # nor a card a GPS-only site
        with self.assertRaisesRegex(UserError, 'archived and restored by TapIn360'):
            card.action_archive()
        with self.assertRaisesRegex(UserError, REFUSED):
            card.unlink()
        with self.assertRaisesRegex(UserError, REFUSED):
            card.copy()

    def test_limit_counts_cards_and_gps_sites(self):
        self.gps_site(self.client_admin, 'Yard 1')
        self.gps_site(self.client_admin, 'Yard 2')
        with self.assertRaisesRegex(ValidationError, '3 locations'):
            self.gps_site(self.client_admin, 'Yard 3')
        usage = self.subscription._tapin_usage()
        self.assertEqual((usage['locations'], usage['gps_sites']), (3, 2))
```

Add to `TestCardSync` in `tests/test_cards.py` (uses its `sync()` / `cards()` helpers; plan has 2 locations):

```python
    def test_gps_only_sites_are_left_alone(self):
        yard = self.env['nfc.attendance.card'].create({'name': 'Yard', 'latitude': 29.35, 'longitude': 48.01})
        for adopt in (False, True):
            with self.subTest(adopt=adopt):
                body = self.sync([master_card('04AA')], adopt=adopt)
                self.assertTrue(yard.active, "a GPS-only site is not in the master's list and must not be archived")
                self.assertEqual([card['card_uid'] for card in body['cards']], ['04AA'])
                self.assertEqual(body['archived'], [])
                self.assertEqual((body['usage']['locations'], body['usage']['gps_sites']), (2, 1))

    def test_bad_card_uid_in_master_list(self):
        self.assertEqual(self.sync([master_card('')], status=400)['error']['code'], 'bad_request')
```

(Use the class's `sync(..., status=400)` form; if its 400 branch returns the error body differently, assert on that.) Update `test_limits.py` `test_usage_counters`: `{'locations': 1, 'users': 1, 'gps_sites': 0}`. Update `test_cards.py` `test_views_offer_no_registration` (it asserts `create="0"`/`delete="0"`): the list and form now allow New and Delete (for GPS-only sites) and keep `duplicate="0"`. Add to `test_seats.py` `test_vacate_without_history_resets_in_place`: set `seat.sudo().nfc_checkin_method = 'anywhere'` before vacating, assert `'card'` after.

- [ ] **Step 2: Run `/tapin_tenant` → FAIL.**

- [ ] **Step 3: `tapin_tenant/models/nfc_card.py`:**

```python
class NfcAttendanceCard(models.Model):
    _inherit = 'nfc.attendance.card'

    # Card sites are registered by TapIn (the master pushes the card UID and the active state); HR
    # edits their name, point, radius and note, and owns GPS-only sites (no UID) entirely.
    card_uid = fields.Char(readonly=True)

    @api.constrains('active')
    def _tapin_check_location_limit(self):
        """§6.1: locations = active sites (cards and GPS-only sites); creating or reactivating beyond
        the plan is refused."""
        if any(card.active for card in self):
            self.env['tapin.subscription']._tapin_get()._tapin_check_limit('locations')

    # (_tapin_registration_locked, _tapin_refuse unchanged)

    @api.model_create_multi
    def create(self, vals_list):
        if any(normalize_card_uid(vals.get('card_uid')) for vals in vals_list) and self._tapin_registration_locked():
            raise UserError(self.env._(
                "NFC cards are registered by TapIn360. Contact TapIn360 support to add a card."))
        return super().create(vals_list)

    def copy_data(self, default=None):
        if self.filtered('card_uid') and self._tapin_registration_locked():
            raise UserError(self.env._(
                "NFC cards are registered by TapIn360. Contact TapIn360 support to add a card."))
        return super().copy_data(default)

    def write(self, vals):
        if self._tapin_registration_locked():
            if 'card_uid' in vals and any(
                    card.card_uid != normalize_card_uid(vals['card_uid']) for card in self):
                self._tapin_refuse(self.env._("The card UID is registered by TapIn360 and cannot be changed."))
            if 'active' in vals and any(
                    card.card_uid and card.active != bool(vals['active']) for card in self):
                self._tapin_refuse(self.env._(
                    "NFC cards are archived and restored by TapIn360, not in this portal."))
        return super().write(vals)

    @api.ondelete(at_uninstall=False)
    def _tapin_unlink_refused(self):
        if self.filtered('card_uid') and self._tapin_registration_locked():
            self._tapin_refuse(self.env._("NFC cards are registered by TapIn360 and cannot be deleted here."))
```

(The field-level `active = fields.Boolean(readonly=True)` line is removed so HR can archive GPS-only sites from the web client; the model still refuses it for card sites.)

- [ ] **Step 4: `models/tapin_master_api.py`:** in `_tapin_parse_cards` `if not UID_HEX.fullmatch(uid or ''):`; in `_tapin_apply_cards` `existing = {card.card_uid: card for card in Card.search([('card_uid', '!=', False)])}`; in `_tapin_cards_state` search `[('card_uid', '!=', False)]`. Update the module docstring's usage lines to `"usage": {"locations", "users", "gps_sites"}` and one sentence: "GPS-only sites (no card UID) belong to the client: the card list never contains, archives or adopts them."

- [ ] **Step 5: `models/tapin_subscription.py` `_tapin_usage`:**

```python
    def _tapin_usage(self):
        """Locations = active sites (cards and GPS-only sites); gps_sites = active GPS-only sites (the
        master counts them against the locations left for cards); users = active employee seats."""
        env = self.env(su=True)
        Site = env['nfc.attendance.card'].with_context(active_test=True)
        return {
            'locations': Site.search_count([]),
            'users': env['hr.employee'].with_context(active_test=True).search_count([('tapin_seat', '=', True)]),
            'gps_sites': Site.search_count([('card_uid', '=', False)]),
        }
```

- [ ] **Step 6: `models/hr_employee.py` `_tapin_free_seat`:** in the in-place reset `values.update(...)` add `nfc_checkin_method='card'`.

- [ ] **Step 7: `views/nfc_card_views.xml`:** list and form attribute blocks keep only `<attribute name="duplicate">0</attribute>` (New and Delete allowed: GPS-only sites). Form: the "Registered by TapIn360…" div gets `invisible="site_type == 'gps'"`; add after it
```xml
<div class="text-muted small" colspan="2" invisible="site_type != 'gps'">
    GPS-only site: employees with the Card or GPS or the Anywhere check-in method check in here with the
    app's button. It counts as one location of your plan.
</div>
```
Action help override:
```xml
<p class="o_view_nocontent_smiling_face">No site yet</p>
<p>Sites with an NFC card are registered by TapIn360: use Add locations to buy one, then set its latitude, longitude and radius here.</p>
<p>You can also add GPS-only sites yourself (New): a map point and a radius, no card. Each site counts as one location.</p>
```

- [ ] **Step 8: Run `/tapin_tenant` and `/nfc_attendance` in `tapin_b_client` → PASS.**

### Task O7: tapin_master — GPS sites use paid locations

**Files:** Modify `tapin_master/models/tapin_tenant.py`, `models/tapin_card.py`, `views/tapin_tenant_views.xml`, `views/portal_templates.xml`; tests in `tests/test_cards.py`.

- [ ] **Step 1: Failing test** (add to `TestCards`):

```python
    def test_gps_sites_use_locations(self):
        """GPS-only sites the client reports in its sync use paid locations: fewer cards fit."""
        self.pool.usage = {'locations': 1, 'users': 3, 'gps_sites': 1}
        self.tenant._tapin_push()
        self.assertEqual(self.tenant.usage_gps_sites, 1)
        self.card('04AA')
        with self.assertRaisesRegex(ValidationError, 'uses 1 of them for GPS-only sites, so it can have at most 1'):
            self.card('04BB')
        self.pool.usage = {'locations': 1, 'users': 3}           # an older client: no gps_sites
        self.tenant._tapin_push()
        self.assertEqual(self.tenant.usage_gps_sites, 0)
        self.card('04BB')
```

- [ ] **Step 2: Run → FAIL.**

- [ ] **Step 3: Implement.** `tapin_tenant.py`:
```python
    usage_gps_sites = fields.Integer(
        string="GPS Sites Used", readonly=True,
        help="GPS-only sites the client created (no NFC card). Each one uses a paid location, like a card.")
```
In the sync loop values: `'usage_gps_sites': usage.get('gps_sites', 0) if usage else tenant.usage_gps_sites,`; in provisioning: `'usage_gps_sites': usage.get('gps_sites', 0),`.

`tapin_card.py` `_check_location_limit` loop:
```python
        for tenant in tenants:
            cards = counts.get(tenant, 0)
            if cards + tenant.usage_gps_sites <= tenant.locations:
                continue
            if tenant.usage_gps_sites:
                raise ValidationError(self.env._(
                    "%(client)s pays for %(locations)s locations and uses %(gps)s of them for GPS-only sites, so it "
                    "can have at most %(cards)s active NFC cards. Archive a card or increase the client's locations "
                    "first.",
                    client=tenant.display_name, locations=tenant.locations, gps=tenant.usage_gps_sites,
                    cards=max(0, tenant.locations - tenant.usage_gps_sites)))
            raise ValidationError(self.env._(
                "%(client)s pays for %(locations)s locations, so it can have at most %(locations)s active "
                "NFC cards. Archive a card or increase the client's locations first.",
                client=tenant.display_name, locations=tenant.locations))
```

Views: tenant list `<field name="usage_gps_sites" optional="hide"/>` after `usage_locations`; form `<field name="usage_gps_sites"/>` after `usage_locations`. Portal (`portal_templates.xml` line ~77):
```xml
<p class="small text-muted mb-0">Usage at the last update: <t t-out="tenant.usage_locations"/> locations<t t-if="tenant.usage_gps_sites"> (<t t-out="tenant.usage_locations - tenant.usage_gps_sites"/> cards + <t t-out="tenant.usage_gps_sites"/> GPS sites)</t>, <t t-out="tenant.usage_users"/> users.</p>
```

- [ ] **Step 4: Run `/tapin_master` → PASS** (adjust `test_portal.py` only if it compares that sentence).

### Task O8: Arabic for the three modules

- [ ] **Step 1:** For each of `nfc_attendance`, `tapin_tenant`, `tapin_master`: export a fresh template from the test DB (`$PY $ODOO/odoo-bin i18n export --help` for the syntax) to `$SCRATCH/<module>.pot`; if the module ships a `.pot`, replace it with the fresh export.
- [ ] **Step 2:** List the msgids of the fresh export that are missing from `i18n/ar.po` (small script with `odoo.tools.translate.PoFileReader`, run with `$PY`); add each with Arabic, in Odoo's `.po` format and with the same `#.`/`#:` comments the export gives. Remove entries whose msgid no longer exists (e.g. "Check-In Card", "Check-Out Card", "NFC Cards" if unused). Do not reflow untouched entries.
- [ ] **Step 3: Glossary (match the existing catalogue: check-in = «الحضور», check-out = «الانصراف», site = «الموقع»):**

| English | Arabic |
|---|---|
| Your check-in method is the NFC card. Tap the card or ask HR. | طريقة تسجيل حضورك هي بطاقة NFC. المس البطاقة أو راجع قسم الموارد البشرية. |
| Your company has no sites set up yet. Ask HR. | لم تُعِدّ شركتك أي موقع بعد. راجع قسم الموارد البشرية. |
| Outside sites | خارج المواقع |
| Outside sites · %(distance)s from %(site)s | خارج المواقع · على بعد %(distance)s من %(site)s |
| You are %(distance)s from %(site)s. Move closer to the site. | أنت على بُعد %(distance)s من %(site)s. اقترب من الموقع. |
| Site / Sites | الموقع / المواقع |
| Site Type | نوع الموقع |
| Card / GPS only / GPS / Anywhere / Card or GPS | البطاقة / GPS فقط / GPS / من أي مكان / البطاقة أو GPS |
| Card sites / GPS-only sites | مواقع البطاقات / مواقع GPS فقط |
| Check-in Method (employee) / Check-in (group) | طريقة تسجيل الحضور / تسجيل الحضور |
| Check-In Site / Check-Out Site | موقع الحضور / موقع الانصراف |
| Check-In Method / Check-Out Method / Method | طريقة الحضور / طريقة الانصراف / الطريقة |
| All methods | كل الطرق |
| Card required / No sites | البطاقة مطلوبة / لا توجد مواقع |
| GPS Sites Used | مواقع GPS المستخدمة |

Translate the remaining new strings (help texts, constraint message, view texts, action helps, master limit message, portal sentence) in the same register.
- [ ] **Step 4:** Run each module's `test_i18n` (placeholders kept, nothing untranslated) and re-run Step 2's script: zero missing msgids.

### Task O9: Full gates — fresh install, upgrade path

- [ ] **Step 1: Fresh installs with tests** (all must end `0 failed, 0 error(s)`; record the counts):
  - `tapin_b_nfc`: `-i nfc_attendance --test-tags /nfc_attendance` (with the HOOT run of O5).
  - `tapin_b_client`: `-i nfc_attendance,tapin_tenant --test-tags /nfc_attendance,/tapin_tenant`.
  - `tapin_b_master`: `-i tapin_master --test-tags /tapin_master`.
- [ ] **Step 2: Upgrade path, client** (old code from `main` in a scratch worktree):
```bash
git -C $CLIENT worktree add $SCRATCH/client-main main
dropdb --if-exists tapin_b_upgrade
$PY $ODOO/odoo-bin --addons-path=$ODOO/addons,$SCRATCH/client-main,$MASTER -d tapin_b_upgrade \
  -i nfc_attendance,tapin_tenant --stop-after-init --http-port=8071
```
Seed with `odoo-bin shell` (same old addons path): one card with a point, one employee (barcode, PIN), one closed `hr.attendance` with `in_mode='nfc'`, `out_mode='nfc'`, `in_nfc_card_id`, one `nfc.attendance.punch` with `card_uid`; `env.cr.commit()`. Then upgrade with the new code: `--addons-path=$ADDONS -u nfc_attendance,tapin_tenant`. Verify in a shell: employee `nfc_checkin_method == 'card'`, attendance in/out method `'card'`, punch `method == 'card'`, card `site_type == 'card'`. Then `-u nfc_attendance,tapin_tenant --test-enable --test-tags /nfc_attendance,/tapin_tenant` on `tapin_b_upgrade` → green. Remove the scratch worktree (`git worktree remove`).
- [ ] **Step 3: Upgrade path, master:** same pattern with `git -C $MASTER worktree add $SCRATCH/master-main main`, install `tapin_master` from it, then `-u tapin_master --test-enable --test-tags /tapin_master` with the new code → green; remove the worktree.

### Task O10: Live HTTP smoke (local) + contract fixture for the app

- [ ] **Step 1:** DB `tapin_b_live` with `nfc_attendance` only; start the server on 8072 in the background (`--http-port=8072 -d tapin_b_live --db-filter=^tapin_b_live$`).
- [ ] **Step 2:** Seed with `odoo-bin shell`: company punch mode auto, photo off, min gap 0; card "Head Office" (point 29.341204, 48.009902, radius 100); GPS-only site "Yard" 500 m north (radius 200); three employees (barcodes 9001/9002/9003, PIN 1234) with methods card / card_or_gps / anywhere.
- [ ] **Step 3:** A Python script in `$SCRATCH` (`$PY -I script.py`, `requests` or `urllib`) that for each employee: logs in (`device.hardware_id` distinct per employee), GETs status, then punches: card tap at Head Office; button inside Yard; button 3 km away; with `Accept-Language: en` and once `ar`. Print status codes and bodies; assert the contract of section 1. Save one real login body and one status body per method to `$SCRATCH/contract/*.json` (Agent A's parser is checked against them in R1).
- [ ] **Step 4:** Stop the server. Leave the `tapin_b_*` databases; list them in the report.

**Agent O report:** files changed per repo (`git status --short`), test counts per gate, the upgrade checks, the smoke output summary, anything not done and why.

---

# Part A — App (Agent A)

Before Task A1: `flutter pub get`, run the full suite once and record the baseline count.

### Task A1: `CheckinMethod`, `Site`, settings parsing

**Files:** Modify `lib/core/api/api_models.dart`, `lib/core/api/error_codes.dart`; create `test/core/api/api_models_test.dart`.

- [ ] **Step 1: Failing test** `test/core/api/api_models_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';

void main() {
  const office = Site(id: 7, name: 'Centrix Office', lat: 29.3759, lng: 47.9774, radiusM: 100);
  Map<String, Object?> login(Object? settings) => {
    'token': 't0k3n',
    'employee': {'id': 17, 'name': 'Ahmed Ali'},
    'settings': settings,
  };

  test('login: checkin_method and sites', () {
    final result = LoginResult.fromJson(login({
      'punch_mode': 'auto',
      'photo_required': false,
      'checkin_method': 'card_or_gps',
      'sites': [{'id': 7, 'name': 'Centrix Office', 'lat': 29.3759, 'lng': 47.9774, 'radius_m': 100}],
    }))!;
    expect(result.checkinMethod, CheckinMethod.cardOrGps);
    expect(result.sites, [office]);
  });

  test('a server without the feature: card, no sites', () {
    final result = LoginResult.fromJson(login({'punch_mode': 'auto', 'photo_required': true}))!;
    expect(result.checkinMethod, CheckinMethod.card);
    expect(result.sites, isEmpty);
  });

  test('unknown method → card; unusable site entries are skipped', () {
    final result = LoginResult.fromJson(login({
      'checkin_method': 'teleport',
      'sites': [
        {'id': 7, 'name': 'Centrix Office', 'lat': 29.3759, 'lng': 47.9774, 'radius_m': 100},
        {'id': 'x', 'name': 'Bad'},
        'nonsense',
      ],
    }))!;
    expect(result.checkinMethod, CheckinMethod.card);
    expect(result.sites, [office]);
  });

  test('status: same parsing', () {
    final status = StatusResult.fromJson({
      'employee': {'id': 17, 'name': 'Ahmed Ali'},
      'state': 'checked_out',
      'punch_mode': 'auto',
      'settings': {'checkin_method': 'anywhere', 'sites': <Object?>[]},
    })!;
    expect(status.checkinMethod, CheckinMethod.anywhere);
    expect(status.sites, isEmpty);
  });

  test('Site JSON round trip; usesButton', () {
    expect(Site.fromJson(office.toJson()), office);
    expect(CheckinMethod.card.usesButton, isFalse);
    expect(CheckinMethod.cardOrGps.usesButton, isTrue);
    expect(CheckinMethod.anywhere.usesButton, isTrue);
  });
}
```

- [ ] **Step 2: Run → FAIL** (types missing).

- [ ] **Step 3: Implement** in `api_models.dart`:

```dart
/// Employee setting `settings.checkin_method` (check-in methods spec §4.1).
enum CheckinMethod {
  card('card'),
  cardOrGps('card_or_gps'),
  anywhere('anywhere');

  const CheckinMethod(this.wire);
  final String wire;

  /// Checks in with the app's button (Card or GPS, Anywhere).
  bool get usesButton => this != card;

  /// Missing or unknown (a server without the feature) → [card].
  static CheckinMethod parse(Object? value) {
    for (final method in values) {
      if (method.wire == value) return method;
    }
    return card;
  }
}

/// A site of the company with a map point (`settings.sites`); never carries a card UID.
class Site {
  const Site({required this.id, required this.name, required this.lat, required this.lng, required this.radiusM});

  final int id;
  final String name;
  final double lat;
  final double lng;
  final double radiusM;

  static Site? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    final lat = json['lat'];
    final lng = json['lng'];
    final radius = json['radius_m'];
    if (id is! int || name is! String || lat is! num || lng is! num || radius is! num) return null;
    return Site(id: id, name: name, lat: lat.toDouble(), lng: lng.toDouble(), radiusM: radius.toDouble());
  }

  /// `settings.sites`; entries that are not a usable site are skipped.
  static List<Site> listFromJson(Object? json) =>
      json is List ? [for (final item in json) ?Site.fromJson(item)] : const [];

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'lat': lat, 'lng': lng, 'radius_m': radiusM};

  @override
  bool operator ==(Object other) =>
      other is Site &&
      other.id == id &&
      other.name == name &&
      other.lat == lat &&
      other.lng == lng &&
      other.radiusM == radiusM;

  @override
  int get hashCode => Object.hash(id, name, lat, lng, radiusM);
}
```

`LoginResult` and `StatusResult` each gain `this.checkinMethod = CheckinMethod.card, this.sites = const []` (fields `final CheckinMethod checkinMethod; final List<Site> sites;`) and in `fromJson`:
```dart
      checkinMethod: CheckinMethod.parse(settings is Map ? settings['checkin_method'] : null),
      sites: Site.listFromJson(settings is Map ? settings['sites'] : null),
```
`error_codes.dart`: add `cardRequired = 'card_required'` ("Button check-in by an employee whose method is the card. Final.") and `noSites = 'no_sites'` ("Card or GPS, and the company has no site with a map point. Final."); add both to `all`.

- [ ] **Step 4: Run → PASS.**

### Task A2: Session, storage, controller

**Files:** Modify `lib/core/session/session.dart`, `lib/core/storage/session_store.dart`, `lib/core/session/session_controller.dart`, `lib/app/providers.dart`; tests next to the existing session store / controller tests (use the in-memory `KeyValueStore` fake and harness those tests already use).

- [ ] **Step 1: Failing tests:**
  - session store: `saveLogin(..., checkinMethod: CheckinMethod.anywhere, sites: [office])` then a new `SessionStore` over the same KV `load()`s `checkinMethod == anywhere` and `sites == [office]`; `saveEmployee` with `card` and `[]` overwrites both; corrupt `sites` JSON in the KV → `load()` gives `[]` (not a reset of the whole session); nothing stored → `card`, `[]`.
  - session controller: a login answer with `card_or_gps` + one site → `state.checkinMethod`/`state.sites` set and persisted; `applyStatus` with `card`/`[]` replaces them.
- [ ] **Step 2: Run → FAIL.**
- [ ] **Step 3: Implement.**
  - `Session`: fields `final CheckinMethod checkinMethod;` (default `CheckinMethod.card`) and `final List<Site> sites;` (default `const []`), doc "`settings.checkin_method` / `settings.sites` (check-in methods)". Carry them in `withLogin`, `withStatus` (new optional named params `checkinMethod`, `sites` with the defaults), `loggedOut` and `_copy`.
  - `SessionStore`: keys `_kCheckinMethod = 'checkin_method'`, `_kSites = 'sites'`; `_read` adds
    ```dart
      checkinMethod: CheckinMethod.parse(await _kv.read(_kCheckinMethod)),
      sites: _decodeSites(await _kv.read(_kSites)),
    ```
    with
    ```dart
    static List<Site> _decodeSites(String? json) {
      if (json == null) return const [];
      try {
        return Site.listFromJson(jsonDecode(json));
      } on FormatException {
        return const [];
      }
    }
    ```
    `saveLogin` / `saveEmployee` gain `CheckinMethod checkinMethod = CheckinMethod.card, List<Site> sites = const []` and write `checkinMethod.wire` and `jsonEncode([for (final site in sites) site.toJson()])`.
  - `SessionController.login` and `applyStatus`: pass `value.checkinMethod` / `value.sites` (resp. `status.…`) to storage and to `withLogin` / `withStatus`.
  - `providers.dart` `homeControllerProvider` initial `HomeState`: `checkinMethod: session.checkinMethod, sites: session.sites` (after Task A5 adds them).
- [ ] **Step 4: Run → PASS** (whole `test/core/session` and storage folders).

### Task A3: Site status (pure Dart)

**Files:** Create `lib/core/location/site_status.dart`, `test/core/location/site_status_test.dart`.

- [ ] **Step 1: Failing test:**

```dart
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/site_status.dart';

const office = Site(id: 7, name: 'Centrix Office', lat: 29.3759, lng: 47.9774, radiusM: 100);

/// A fix [meters] due north of [office] (haversine distance is exact on a meridian).
GpsFix north(double meters, {double accuracy = 0, Site from = office}) => GpsFix(
  lat: from.lat + meters / 6371008.8 * 180 / math.pi,
  lng: from.lng,
  accuracyM: accuracy,
  isMocked: false,
  capturedAt: DateTime.utc(2026, 11, 27, 6),
);

void main() {
  SiteStatus status(GpsFix? fix, {List<Site> sites = const [office], CheckinMethod method = CheckinMethod.cardOrGps,
      bool locationOff = false}) =>
      siteStatusOf(method: method, sites: sites, fix: fix, locationOff: locationOff);

  test('haversine matches the server (1,234 m due north)', () {
    final fix = north(1234);
    expect(haversineM(office.lat, office.lng, fix.lat, fix.lng), closeTo(1234, 0.01));
  });

  test('inside = distance ≤ radius + min(accuracy, 50 m)', () {
    expect(status(north(99.7)), isA<SiteAt>());
    expect(status(north(100.3)), isA<SiteNear>());
    expect(status(north(119.7, accuracy: 20)), isA<SiteAt>());
    expect(status(north(149.7, accuracy: 80)), isA<SiteAt>(), reason: 'accuracy capped at 50 m');
    expect(status(north(150.3, accuracy: 80)), isA<SiteNear>());
  });

  test('Card or GPS outside → near(nearest site, distance)', () {
    final near = status(north(1234)) as SiteNear;
    expect(near.site, office);
    expect(near.distanceM, closeTo(1234, 0.01));
  });

  test('Anywhere outside → outside(nearest site, distance); no sites → outside()', () {
    final outside = status(north(1234), method: CheckinMethod.anywhere) as SiteOutside;
    expect(outside.site, office);
    expect(outside.distanceM, closeTo(1234, 0.01));
    final none = status(north(5), method: CheckinMethod.anywhere, sites: const []) as SiteOutside;
    expect(none.site, isNull);
    expect(none.distanceM, isNull);
  });

  test('nearest in-range site wins, even when a nearer site does not hold the phone', () {
    final gate = Site(id: 8, name: 'Gate', lat: north(40).lat, lng: office.lng, radiusM: 100);
    expect((status(north(50), sites: [office, gate]) as SiteAt).site, gate);
    final kiosk = Site(id: 9, name: 'Kiosk', lat: north(650).lat, lng: office.lng, radiusM: 20);
    final campus = Site(id: 10, name: 'Campus', lat: north(900).lat, lng: office.lng, radiusM: 400);
    expect((status(north(600), sites: [office, kiosk, campus]) as SiteAt).site, campus);
  });

  test('no fix → noFix; location off wins', () {
    expect(status(null), isA<SiteNoFix>());
    expect(status(north(0), locationOff: true), isA<SiteLocationOff>());
  });

  test('distance text parts: metres under 1,000 m, else km with one decimal', () {
    expect(distanceParts(350.4), (key: 'home.distance_m', n: '350'));
    expect(distanceParts(999.4), (key: 'home.distance_m', n: '999'));
    expect(distanceParts(999.6), (key: 'home.distance_km', n: '1.0'));
    expect(distanceParts(1234), (key: 'home.distance_km', n: '1.2'));
  });
}
```

- [ ] **Step 2: Run → FAIL.**
- [ ] **Step 3: Implement `lib/core/location/site_status.dart`:**

```dart
import 'dart:math' as math;

import '../api/api_models.dart';
import 'gps_fix.dart';

/// Same constants as the server (nfc_attendance `nfc_api.py`).
const earthRadiusM = 6371008.8;
const accuracyCapM = 50.0;

double haversineM(double lat1, double lng1, double lat2, double lng2) {
  double rad(double degrees) => degrees * math.pi / 180;
  final phi1 = rad(lat1);
  final phi2 = rad(lat2);
  final dPhi = phi2 - phi1;
  final dLambda = rad(lng2 - lng1);
  final a = math.pow(math.sin(dPhi / 2), 2) +
      math.cos(phi1) * math.cos(phi2) * math.pow(math.sin(dLambda / 2), 2);
  return 2 * earthRadiusM * math.asin(math.sqrt(math.min(1.0, a.toDouble())));
}

/// Where the phone is, for the Home status line (check-in methods spec §5.2).
sealed class SiteStatus {
  const SiteStatus();
}

/// Inside [site]'s radius: the button records this site.
final class SiteAt extends SiteStatus {
  const SiteAt(this.site);
  final Site site;
}

/// Card or GPS, outside every site: [distanceM] from the nearest one.
final class SiteNear extends SiteStatus {
  const SiteNear(this.site, this.distanceM);
  final Site site;
  final double distanceM;
}

/// Anywhere outside every site (or Card or GPS with no site at all): [site] and [distanceM] are
/// the nearest site, null when the company has none.
final class SiteOutside extends SiteStatus {
  const SiteOutside(this.site, this.distanceM);
  final Site? site;
  final double? distanceM;
}

/// No fresh GPS fix yet.
final class SiteNoFix extends SiteStatus {
  const SiteNoFix();
}

/// Location permission or service off (the location banner explains).
final class SiteLocationOff extends SiteStatus {
  const SiteLocationOff();
}

/// The server's rule (`_nfc_button_place`): inside = distance ≤ radius + min(accuracy, 50 m); among
/// the sites holding the phone the nearest wins; outside every site the nearest site is named.
SiteStatus siteStatusOf({
  required CheckinMethod method,
  required List<Site> sites,
  required GpsFix? fix,
  required bool locationOff,
}) {
  if (locationOff) return const SiteLocationOff();
  if (fix == null) return const SiteNoFix();
  final allowance = math.min(fix.accuracyM, accuracyCapM);
  Site? nearest;
  double? nearestM;
  Site? inside;
  double? insideM;
  for (final site in sites) {
    final distance = haversineM(site.lat, site.lng, fix.lat, fix.lng);
    if (nearestM == null || distance < nearestM) {
      nearest = site;
      nearestM = distance;
    }
    if (distance <= site.radiusM + allowance && (insideM == null || distance < insideM)) {
      inside = site;
      insideM = distance;
    }
  }
  if (inside != null) return SiteAt(inside);
  if (method == CheckinMethod.cardOrGps && nearest != null) return SiteNear(nearest, nearestM!);
  return SiteOutside(nearest, nearestM);
}

/// Translation key and number for a distance: under 1,000 m "350 m", from 1 km "1.2 km".
({String key, String n}) distanceParts(double meters) {
  final rounded = meters.round();
  return rounded < 1000
      ? (key: 'home.distance_m', n: '$rounded')
      : (key: 'home.distance_km', n: (meters / 1000).toStringAsFixed(1));
}
```

- [ ] **Step 4: Run → PASS.**

### Task A4: Button check-in in `TapService`

**Files:** Modify `lib/core/tap/punch_body.dart`, `lib/core/tap/tap_service.dart`, `lib/core/tap/tap_outcome.dart`; tests in `test/core/tap/tap_service_test.dart` (and the punch body test if one exists).

- [ ] **Step 1: Failing tests** (add to `tap_service_test.dart`, reusing its `setUp`):

```dart
  group('button check-in (Card or GPS, Anywhere)', () {
    test('same flow as a tap, but no card_uid in the punch', () async {
      final outcome = await service.handleButton(mode: PunchMode.auto);
      expect(outcome, isA<TapSent>());
      expect((outcome as TapSent).byButton, isTrue);
      final body = sent.single;
      expect(body.containsKey('card_uid'), isFalse);
      expect(body['action'], 'auto');
      expect(body['offline'], isFalse);
      expect((body['location']! as Map)['accuracy_m'], 19);
      expect(body['device'], {'hardware_id': 'a1b2c3d4e5f60718', 'local_ip': '192.168.1.25'});
    });

    test('manual mode sends the pressed action; none → needs action, nothing stored', () async {
      expect(await service.handleButton(mode: PunchMode.manual), isA<TapNeedsAction>());
      expect(sent, isEmpty);
      await service.handleButton(mode: PunchMode.manual, selected: PunchAction.checkOut);
      expect(sent.single['action'], 'check_out');
    });

    test('needs a GPS fix', () async {
      fix = null;
      expect(await service.handleButton(mode: PunchMode.auto), isA<TapNoGps>());
      expect(sent, isEmpty);
    });

    test('two presses in a row are both processed (no card debounce)', () async {
      await service.handleButton(mode: PunchMode.auto);
      await service.handleButton(mode: PunchMode.auto);
      expect(sent, hasLength(2));
    });

    test('an unanswered button check-in is saved and resent later, still without card_uid', () async {
      answer = (_) => const ApiUnreachable('timeout');
      final outcome = await service.handleButton(mode: PunchMode.auto);
      expect(outcome, isA<TapSaved>());
      expect((outcome as TapSaved).byButton, isTrue);
      answer = (_) => const ApiOk(PunchResult(result: 'check_in', message: 'ok'));
      await queue.flush();
      expect(sent, hasLength(2));
      expect(sent.last.containsKey('card_uid'), isFalse);
      expect(sent.last['offline'], isTrue);
    });

    test('a card tap is unchanged: card_uid sent, not byButton', () async {
      final outcome = await service.handle('04DB8FE23B1590', mode: PunchMode.auto) as TapSent;
      expect(outcome.byButton, isFalse);
      expect(sent.single['card_uid'], '04DB8FE23B1590');
    });
  });
```

Also add a photo case mirroring the file's existing photo tests: `handleButton(photoRequired: true, takePhoto: …)` sends the photo; `takePhoto` returning null → `TapCancelled`, nothing sent.

- [ ] **Step 2: Run → FAIL.**
- [ ] **Step 3: Implement.**
  - `punch_body.dart`: `required String? cardUid` (doc: "null: a button check-in — the key is left out") and `'card_uid': ?cardUid,`.
  - `tap_outcome.dart`: `TapSent` and `TapSaved` gain `this.byButton = false` / `final bool byButton;` ("Check in / Check out button: no card was read").
  - `tap_service.dart`: `handle` keeps action resolution, debounce and `onAccepted`, then `return _record(uid, action, readAt, photoRequired: photoRequired, takePhoto: takePhoto);`. New public method and the extracted body:
    ```dart
      /// Check in / Check out button (check-in methods §5.3): the tap flow without a card. No
      /// debounce (the button is disabled while one is processed) and no `card_uid` in the punch.
      Future<TapOutcome> handleButton({
        required PunchMode mode,
        PunchAction? selected,
        bool photoRequired = false,
        Future<PunchPhoto?> Function()? takePhoto,
        void Function()? onAccepted,
      }) async {
        final action = resolvePunchAction(mode, selected);
        if (action == null) return const TapNeedsAction();
        final pressedAt = _now();
        onAccepted?.call();
        return _record(null, action, pressedAt, photoRequired: photoRequired, takePhoto: takePhoto);
      }

      /// Photo → GPS fix → store as Waiting → send (spec §6.2 steps after the debounce).
      /// [uid] null: a button check-in.
      Future<TapOutcome> _record(
        String? uid,
        PunchAction action,
        DateTime readAt, {
        required bool photoRequired,
        Future<PunchPhoto?> Function()? takePhoto,
      }) async {
        // ... the existing body of handle() from `final fixWhileCamera = _fixForTap();` to the end,
        // with `cardUid: uid` and `byButton: uid == null` on every TapSent / TapSaved it builds.
      }
    ```
- [ ] **Step 4: Run the whole `test/core` → PASS.**

### Task A5: `HomeState` and `HomeController`

**Files:** Modify `lib/features/home/home_state.dart`, `home_controller.dart`, `home_actions.dart`; tests: a controller test next to `test/features/home/access_switched_off_test.dart` using its harness.

- [ ] **Step 1: Failing tests** (controller):
  - `applySession` with a `card_or_gps` session + `[office]` sets `state.checkinMethod`/`state.sites`.
  - GPS listener: a fresh fix inside the office → `state.siteStatus` is `SiteAt`; a stale or missing fix → `SiteNoFix`.
  - `onCheckInButton(null)` when `buttonEnabled` → calls `TapService.handleButton`, ends with `processing == false` and the result shown.
  - `onCheckInButton` when not enabled (Card or GPS outside) → `TapIgnored`, no punch sent.
  - A `card_required` rejection → `refreshStatus()` runs; the status answer has `checkin_method: card` → `state.checkinMethod == CheckinMethod.card` (the card UI comes back).
- [ ] **Step 2: Run → FAIL.**
- [ ] **Step 3: Implement.**
  - `HomeState`: new fields `checkinMethod` (default `CheckinMethod.card`), `sites` (default `const []`), `gpsFix` (`GpsFix?`, the latest **fresh** fix) with `copyWith` support (`gpsFix` uses the `_unset` pattern). Getters:
    ```dart
      /// Card or GPS / Anywhere: the Check in / Check out button is shown.
      bool get usesButton => checkinMethod.usesButton;

      SiteStatus get siteStatus => siteStatusOf(
        method: checkinMethod,
        sites: sites,
        fix: gpsKind == GpsKind.fix ? gpsFix : null,
        locationOff: locationBlocked || gpsKind == GpsKind.error,
      );

      /// Card or GPS: only inside a site; Anywhere: with a GPS fix.
      bool get buttonEnabled {
        if (!usesButton || blocked || processing || result != null) return false;
        return switch (siteStatus) {
          SiteAt() => true,
          SiteOutside() => checkinMethod == CheckinMethod.anywhere,
          _ => false,
        };
      }
    ```
    and `nfcBlocked` becomes `!usesButton && nfc != null && (…existing…)` (phones without NFC and iPads can use the button).
  - `HomeController`: `applySession` also copies `checkinMethod` and `sites`; `_onGps` adds `gpsFix: kind == GpsKind.fix ? fix : null`. Extract the outcome `switch` of `onCardRead` into `void _show(TapOutcome outcome)` (unchanged behaviour) and add:
    ```dart
      /// Check in / Check out button (Card or GPS, Anywhere). [action] null in automatic mode.
      Future<TapOutcome> onCheckInButton(PunchAction? action, {Future<PunchPhoto?> Function()? takePhoto}) async {
        if (!state.buttonEnabled) return const TapIgnored();
        final outcome = await _taps.handleButton(
          mode: state.punchMode,
          selected: action,
          photoRequired: state.photoRequired,
          takePhoto: takePhoto,
          onAccepted: () => state = state.copyWith(processing: true),
        );
        if (!mounted) return outcome;
        _show(outcome);
        return outcome;
      }
    ```
  - `HomeActions`: `void checkIn(PunchAction? action);` ("Check in / Check out button; null in automatic mode"). Update **every** implementer (Home screen in A6, all test fakes — `grep -rn "implements HomeActions" lib test`).
- [ ] **Step 4: Run `test/features/home` → PASS.**

### Task A6: Home UI, banners, result overlay

**Files:** Create `lib/features/home/widgets/site_status_line.dart`; modify `home_view.dart`, `widgets/tap_panel.dart`, `widgets/home_banners.dart`, `home_screen.dart`, `lib/features/result/result_overlay.dart`; tests in `test/features/home/home_view_test.dart` (+ result overlay test if present).

- [ ] **Step 1: Failing widget tests** — in `home_view_test.dart`: `RecordingActions.checkIn` → `calls.add('checkIn:${action?.wire ?? 'auto'}')`; `state()` gains `CheckinMethod method = CheckinMethod.card, List<Site> sites = const [], GpsFix? fix` passed as `checkinMethod`, `sites`, `gpsFix`. Add (with the `north()` helper of Task A3 and `office`):

```dart
  group('check-in methods', () {
    testWidgets('card method: unchanged (no site line, no Check in button)', (tester) async {
      await pump(tester, state());
      expect(find.byKey(const Key('home.site_status')), findsNothing);
      expect(find.byKey(const Key('home.check_button')), findsNothing);
    });

    testWidgets('Card or GPS at a site: "At Centrix Office", Check out (checked in) enabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, sites: const [office], fix: north(20)));
      expect(find.text('At Centrix Office'), findsOneWidget);
      final button = find.byKey(const Key('home.check_button'));
      expect(find.descendant(of: button, matching: find.text('Check out')), findsOneWidget);
      await tester.tap(button);
      expect(actions.calls, ['checkIn:auto']);
    });

    testWidgets('Card or GPS outside: "1.2 km from Centrix Office", button disabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, sites: const [office], fix: north(1234),
          status: StatusKind.checkedOut));
      expect(find.text('1.2 km from Centrix Office'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNull);
    });

    testWidgets('Anywhere outside: "Outside sites · 350 m from Centrix Office", button enabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, sites: const [office], fix: north(350),
          status: StatusKind.checkedOut));
      expect(find.text('Outside sites · 350 m from Centrix Office'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNotNull);
    });

    testWidgets('Anywhere, company without sites: "Outside sites"', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, fix: north(0)));
      expect(find.text('Outside sites'), findsOneWidget);
    });

    testWidgets('no fix yet: "Finding your location…", button disabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, sites: const [office], gps: GpsKind.searching));
      expect(find.text('Finding your location…'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNull);
    });

    testWidgets('location denied: banner, no site line, no button', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, location: LocationAccess.denied));
      expect(find.text('Location is needed to record attendance.'), findsOneWidget);
      expect(find.byKey(const Key('home.site_status')), findsNothing);
      expect(find.byKey(const Key('home.check_button')), findsNothing);
    });

    testWidgets('manual mode: two buttons that check in / out directly', (tester) async {
      await pump(tester, state(mode: PunchMode.manual, method: CheckinMethod.anywhere, fix: north(0)));
      await tester.tap(find.byKey(const Key('home.check_in_button')));
      await tester.tap(find.byKey(const Key('home.check_out_button')));
      expect(actions.calls, ['checkIn:check_in', 'checkIn:check_out']);
    });

    testWidgets('iPhone automatic: Scan card stays as a secondary button', (tester) async {
      await pump(tester, state(ios: true, method: CheckinMethod.cardOrGps, sites: const [office], fix: north(0)));
      expect(find.byKey(const Key('home.check_button')), findsOneWidget);
      expect(find.byKey(const Key('home.scan')), findsOneWidget);
    });

    testWidgets('phone without NFC: no banner, the button still works', (tester) async {
      await pump(tester, state(ios: true, nfc: NfcAvailability.unsupported, method: CheckinMethod.anywhere,
          fix: north(0)));
      expect(find.text('This phone has no NFC. Use another phone.'), findsNothing);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNotNull);
    });

    testWidgets('Arabic', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, sites: const [office], fix: north(1234)),
          locale: const Locale('ar'));
      expect(find.text('على بعد 1.2 كم من Centrix Office'), findsOneWidget);
      // existing ar.json value of home.check_out (do not change existing keys)
      expect(find.descendant(of: find.byKey(const Key('home.check_button')), matching: find.text('تسجيل الخروج')),
          findsOneWidget);
    });
  });
```

Result overlay tests (if the overlay has a test file, else add one): `TapSent(byButton: true)` shows "Location recorded" (not "Within range of the card"); `TapSaved(byButton: true, photoTaken: true)` shows "Location and photo recorded"; `TapRejected(code: 'card_required')` shows the reason row "NFC card required".

- [ ] **Step 2: Run → FAIL.**
- [ ] **Step 3: Implement.**
  - `widgets/site_status_line.dart`:
    ```dart
    import 'package:easy_localization/easy_localization.dart';
    import 'package:flutter/material.dart';

    import '../../../app/tokens.dart';
    import '../../../core/location/site_status.dart';
    import '../../common/tapin_widgets.dart';
    import '../home_state.dart';

    /// "At Centrix Office" / "1.2 km from Centrix Office" / "Outside sites · …" / "Finding your location…"
    /// under the status card (check-in methods §5.3). Nothing while location is off (the banner says why).
    class SiteStatusLine extends StatelessWidget {
      const SiteStatusLine({super.key, required this.state});

      final HomeState state;

      @override
      Widget build(BuildContext context) {
        final (text, color, icon) = switch (state.siteStatus) {
          SiteAt(:final site) => (
            'home.site_at'.tr(namedArgs: {'site': site.name}),
            TapInColors.successStrong,
            Icons.where_to_vote_rounded,
          ),
          SiteNear(:final site, :final distanceM) => (
            'home.site_near'.tr(namedArgs: {'distance': distanceLabel(distanceM), 'site': site.name}),
            TapInColors.warning,
            Icons.near_me_outlined,
          ),
          SiteOutside(site: final site?, distanceM: final distance?) => (
            'home.site_outside'.tr(namedArgs: {'distance': distanceLabel(distance), 'site': site.name}),
            TapInColors.inkMuted,
            Icons.public_rounded,
          ),
          SiteOutside() => ('home.site_outside_none'.tr(), TapInColors.inkMuted, Icons.public_rounded),
          SiteNoFix() => ('home.site_finding'.tr(), TapInColors.inkMuted, Icons.location_searching_rounded),
          SiteLocationOff() => (null, TapInColors.inkMuted, Icons.location_off_outlined),
        };
        if (text == null) return const SizedBox.shrink();
        return Row(
          key: const Key('home.site_status'),
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text, style: TapInText.bodySmall(arabic: isArabic(context)).copyWith(color: color)),
            ),
          ],
        );
      }
    }

    /// "350 m" / "1.2 km" (Arabic «350 م» / «1.2 كم»).
    String distanceLabel(double meters) {
      final parts = distanceParts(meters);
      return parts.key.tr(namedArgs: {'n': parts.n});
    }
    ```
    (Check `TapInText.bodySmall` / `isArabic` / colour names against `tokens.dart` and `tapin_widgets.dart`; use the existing ones.)
  - `home_view.dart`: after `StatusCard(state: state)` add `if (state.usesButton) ...[const SizedBox(height: TapInSpace.s2), SiteStatusLine(state: state)],`.
  - `tap_panel.dart`: in `_texts()`, after the `blocked` / `processing` lines:
    ```dart
        if (state.usesButton) {
          return ('home.gps_title'.tr(), photo ? 'home.gps_detail_photo'.tr() : 'home.gps_detail'.tr());
        }
    ```
    In `_buttons()`, after the `blocked || processing` guard: `if (state.usesButton) return _checkInButtons();` with
    ```dart
      /// Card or GPS / Anywhere: Check in / Check out (automatic: one button labelled from the status;
      /// manual: both). iPhone in automatic mode keeps Scan card as a secondary button.
      List<Widget> _checkInButtons() {
        VoidCallback? press(PunchAction? action) => state.buttonEnabled ? () => actions.checkIn(action) : null;
        final manual = state.punchMode == PunchMode.manual;
        final checkedIn = state.statusKind == StatusKind.checkedIn;
        return [
          const SizedBox(height: 20),
          if (manual)
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('home.check_in_button'),
                    onPressed: press(PunchAction.checkIn),
                    icon: const Icon(Icons.login_rounded),
                    label: Text('home.check_in'.tr()),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('home.check_out_button'),
                    onPressed: press(PunchAction.checkOut),
                    icon: const Icon(Icons.logout_rounded),
                    label: Text('home.check_out'.tr()),
                  ),
                ),
              ],
            )
          else
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('home.check_button'),
                onPressed: press(null),
                icon: Icon(checkedIn ? Icons.logout_rounded : Icons.login_rounded),
                label: Text(checkedIn ? 'home.check_out'.tr() : 'home.check_in'.tr()),
              ),
            ),
          if (state.isIos && !manual) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const Key('home.scan'),
                onPressed: actions.scan,
                icon: const Icon(Icons.contactless_rounded),
                label: Text('home.scan_card'.tr()),
              ),
            ),
          ],
        ];
      }
    ```
  - `home_banners.dart`: `if (state.nfc == NfcAvailability.unsupported && !state.usesButton)`.
  - `home_screen.dart`: `@override void checkIn(PunchAction? action) => unawaited(_controller.onCheckInButton(action, takePhoto: _takePhoto));`
  - `result_overlay.dart`: `_reasons` gains `'card_required'`, `'no_sites'`; `TapSent` rows: `_Row(_RowKind.ok, byButton ? 'result.row_location'.tr() : 'result.row_in_range'.tr())`; `TapSaved` first row: `byButton ? (photoTaken ? 'result.row_location_photo'.tr() : 'result.row_location'.tr()) : (existing)`.
- [ ] **Step 4: Run `test/features` → PASS.** Check the 390 × 844 layout in EN and AR does not overflow (the widget tests run at that size; `tester.takeException()` must be null).

### Task A7: Texts (EN / AR)

**Files:** `assets/translations/en.json`, `ar.json` (keys sorted the way the file already is; same keys in both — `test/core/l10n_keys_test.dart` enforces it).

- [ ] **Step 1:** `home`:

| Key | English | Arabic |
|---|---|---|
| `site_at` | At {site} | في {site} |
| `site_near` | {distance} from {site} | على بعد {distance} من {site} |
| `site_outside` | Outside sites · {distance} from {site} | خارج المواقع · على بعد {distance} من {site} |
| `site_outside_none` | Outside sites | خارج المواقع |
| `site_finding` | Finding your location… | جارٍ تحديد موقعك… |
| `distance_m` | {n} m | {n} م |
| `distance_km` | {n} km | {n} كم |
| `gps_title` | Record your attendance | سجّل حضورك |
| `gps_detail` | Press the button below. Tapping the card also works. | اضغط الزر أدناه. ويمكنك أيضًا لمس البطاقة. |
| `gps_detail_photo` | Press the button below; the camera opens next. Tapping the card also works. | اضغط الزر أدناه، ثم تُفتح الكاميرا. ويمكنك أيضًا لمس البطاقة. |

`result`: `row_location` "Location recorded" / «تم تسجيل الموقع»; `row_location_photo` "Location and photo recorded" / «تم تسجيل الموقع والصورة»; `reason.card_required` "NFC card required" / «بطاقة NFC مطلوبة»; `reason.no_sites` "No sites set up" / «لا توجد مواقع معدّة».

- [ ] **Step 2:** `flutter test test/core/l10n_keys_test.dart` → PASS.

### Task A8: App gates

- [ ] `flutter analyze lib test` → "No issues found!".
- [ ] `flutter test` → all pass; report baseline → new count.
- [ ] `flutter build apk --debug` and `flutter build ios --debug --no-codesign` succeed (compile check only; nothing is uploaded; do not bump the version).
- [ ] **Agent A report:** files changed (`git status --short`), counts, anything not done and why.

---

# Part R — Integration and review (orchestrator)

- [ ] **R1: Contract cross-check.** Feed the real JSON captured in O10 (`$SCRATCH/odoo/contract/*.json`) through `LoginResult.fromJson` / `StatusResult.fromJson` (a throw-away Dart test in `$SCRATCH/app`, not committed) and check method and sites parse for all three employees.
- [ ] **R2: code-reviewer agent** over the uncommitted diffs of the three repos against the spec and this plan; fix confirmed findings (with tests); re-run the affected gates.
- [ ] **R3: Store texts (local docs, not code):** `~/workspace/tapin360/AppStore-Listing-TapIn360.md` and `PlayStore-Listing-TapIn360.md`: "Requires an iPhone with NFC (iPhone 7 or later) and location access." → "NFC (iPhone 7 or later) is needed for card check-in; location access is required." (EN + AR, Android variant too); review notes: seat 1003 will be set to **Anywhere** (a live data change — only at rollout, with the owner's OK).
- [ ] **R4: Hand-off to the owner:** device test checklist (iPhone + Android; a GPS-only site near the office; one employee per method; inside, outside, offline then online; Arabic), what is uncommitted where, and the rollout order (§7: client modules, then master, then app 1.1.0 with feature A).
