-- =====================================================================
-- The Vault (د والت) — backend schema
-- PostgreSQL 15+ (uses NULLS NOT DISTINCT, gen_random_uuid(), stored generated columns)
--
-- Companion files:  openapi.yaml  (the HTTP contract)  ·  seed.json  (reference data)
-- Names are shared across the three files: enum values here are the values the API sends,
-- table/column names are the names used in API descriptions and in seed.json.
--
-- Conventions
--   * Money is an integer number of TOMAN (bigint, domain `toman`). Never floats, never Rial,
--     except payments.amount_rial at the Shaparak gateway boundary (Toman × 10).
--   * Dates are Gregorian `date`; times are `time(0)` read as Asia/Tehran wall-clock time.
--     The client converts to the Persian (Jalali) calendar. Club years are Jalali years
--     (table club_years) because the owners count the year from Nowruz.
--   * Timestamps are timestamptz.
--   * Every business-rule violation raised by a trigger uses SQLSTATE P0001 (raise_exception)
--     with MESSAGE = the API error code (e.g. 'slot_full', 'insufficient_charge').
--     The API maps that message straight to { error: { code, message_fa, message_en } }.
--   * Privacy: this database lives on the club's own server inside the building — never on a
--     public cloud. Every staff read or write of member data is written to audit_log by the API.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS citext;      -- case-insensitive email

-- ---------------------------------------------------------------------
-- Domains
-- ---------------------------------------------------------------------

-- E.164 mobile. Iranian numbers must be +98 9xxxxxxxxx (the login page normalises 0912…, 98912…, 0098912…).
-- Members abroad may hold +971, +90, +44, +49, +1 … numbers (the login page offers those country codes).
CREATE DOMAIN e164_mobile AS text
  CHECK (VALUE ~ '^\+[1-9][0-9]{6,14}$' AND (VALUE !~ '^\+98' OR VALUE ~ '^\+989[0-9]{9}$'));

-- An amount of money in Toman. Never negative: direction lives in ledger_entries.kind.
CREATE DOMAIN toman AS bigint CHECK (VALUE >= 0);

-- ---------------------------------------------------------------------
-- Enums (values are the API values)
-- ---------------------------------------------------------------------
CREATE TYPE lang                    AS ENUM ('fa', 'en');
CREATE TYPE staff_role              AS ENUM ('reception', 'concierge', 'finance', 'manager', 'owner', 'admin');
CREATE TYPE member_status           AS ENUM ('active', 'suspended', 'resigned', 'expelled');
CREATE TYPE member_tier             AS ENUM ('founding', 'member');
-- app            : bookable by the member in the app (zones 5, 8, 10, 11, 12)
-- concierge_only : arranged only by the concierge (zone 6, the room behind the hidden door)
-- house_offer    : never booked, never sold; the house offers it (zone 13, the Japanese garden)
-- not_bookable   : operational spaces (entrance, door, reception, restrooms, concierge room, art corridor)
CREATE TYPE zone_booking_mode       AS ENUM ('app', 'concierge_only', 'house_offer', 'not_bookable');
CREATE TYPE smoking_policy          AS ENUM ('none', 'cigars_only', 'smoking_no_cigars');
CREATE TYPE meal_service            AS ENUM ('lunch', 'dinner');
CREATE TYPE booking_status          AS ENUM ('held', 'seated', 'completed', 'cancelled', 'no_show');
CREATE TYPE booking_channel         AS ENUM ('app', 'staff', 'concierge');
CREATE TYPE cancel_actor            AS ENUM ('member', 'staff', 'system');
CREATE TYPE event_kind              AS ENUM ('art', 'design', 'music', 'collectors', 'dining', 'other');
CREATE TYPE event_status            AS ENUM ('draft', 'published', 'cancelled');
CREATE TYPE rsvp_status             AS ENUM ('going', 'waitlisted', 'cancelled');
-- The six topics of the concierge page, the garden (asked for from Reserve), and 'other' for free text
-- (courier, dry-cleaning, tailor, a doctor's introduction, pet care, anything else).
CREATE TYPE concierge_topic         AS ENUM ('table_anywhere', 'room6_or_house_table', 'car_and_driver',
                                             'flowers_and_gifts', 'travel_and_tickets', 'humidor_locker',
                                             'japanese_garden', 'other');
CREATE TYPE concierge_tier          AS ENUM ('green', 'yellow', 'red');
CREATE TYPE concierge_status        AS ENUM ('received', 'in_progress', 'done');
CREATE TYPE approval_status         AS ENUM ('not_required', 'pending', 'approved', 'declined');
CREATE TYPE request_channel         AS ENUM ('app', 'phone', 'in_person');
CREATE TYPE message_author          AS ENUM ('member', 'staff', 'system');
CREATE TYPE message_visibility      AS ENUM ('member', 'staff_only');
CREATE TYPE application_status      AS ENUM ('received', 'under_review', 'accepted', 'declined', 'needs_info');
CREATE TYPE application_field       AS ENUM ('art', 'technology', 'media', 'investment', 'hospitality',
                                             'fashion_lifestyle', 'health_wellness', 'architecture_design');
CREATE TYPE application_interest    AS ENUM ('dining', 'art', 'wellness', 'events', 'travel', 'business', 'music');
CREATE TYPE application_how         AS ENUM ('member_introduction', 'event_guest', 'found_ourselves');
CREATE TYPE ledger_kind             AS ENUM ('joining_fee', 'top_up', 'spend', 'carry_over', 'refund');
CREATE TYPE payment_method          AS ENUM ('card', 'bank_transfer', 'desk');
CREATE TYPE top_up_status           AS ENUM ('awaiting_payment', 'pending', 'confirmed', 'rejected', 'failed', 'cancelled');
CREATE TYPE payment_status          AS ENUM ('initiated', 'redirected', 'verified', 'failed', 'cancelled', 'expired');
CREATE TYPE otp_purpose             AS ENUM ('login', 'password_reset', 'set_password', 'staff_mfa');
CREATE TYPE otp_channel             AS ENUM ('sms', 'email');
CREATE TYPE session_subject         AS ENUM ('member', 'staff');
CREATE TYPE auth_method             AS ENUM ('password', 'otp', 'password_reset', 'staff_password_sms');
CREATE TYPE auth_event              AS ENUM ('password_login', 'otp_request', 'otp_resend', 'otp_verify',
                                             'password_forgot', 'password_verify', 'password_reset',
                                             'password_change', 'staff_login', 'staff_mfa_verify');
CREATE TYPE audit_actor             AS ENUM ('staff', 'member', 'system');
CREATE TYPE audit_action            AS ENUM ('read', 'create', 'update', 'delete', 'export', 'login', 'logout', 'send_code');
CREATE TYPE notification_category   AS ENUM ('bookings', 'events', 'concierge', 'account');
CREATE TYPE notification_channel    AS ENUM ('sms', 'push', 'email');
CREATE TYPE notification_state      AS ENUM ('queued', 'sent', 'failed', 'skipped');
CREATE TYPE guest_invitation_source AS ENUM ('booking', 'event', 'door', 'staff');
CREATE TYPE potential_status        AS ENUM ('watching', 'nominated', 'dismissed');
CREATE TYPE story_link              AS ENUM ('none', 'events', 'feature', 'zone', 'concierge_topic');
CREATE TYPE report_status           AS ENUM ('open', 'resolved');
CREATE TYPE job_kind                AS ENUM ('carry_over', 'statement');
CREATE TYPE job_status              AS ENUM ('queued', 'running', 'done', 'failed');
CREATE TYPE delivery_status         AS ENUM ('queued', 'sent', 'failed');
CREATE TYPE contact_verification    AS ENUM ('in_person_card', 'in_person_id_document', 'concierge_callback');

-- ---------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------

-- Iran has had no daylight-saving time since 2022; Asia/Tehran (+03:30) in tzdata handles it.
CREATE FUNCTION tehran_now() RETURNS timestamp LANGUAGE sql STABLE
  AS $$ SELECT (now() AT TIME ZONE 'Asia/Tehran') $$;

CREATE FUNCTION tehran_today() RETURNS date LANGUAGE sql STABLE
  AS $$ SELECT (now() AT TIME ZONE 'Asia/Tehran')::date $$;

-- Generic updated_at maintenance (attached at the end of this file).
CREATE FUNCTION touch_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- Used by append-only tables (ledger_entries, audit_log).
CREATE FUNCTION forbid_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'append_only'
    USING DETAIL = format('%s is append-only: %s is not allowed', TG_TABLE_NAME, TG_OP),
          HINT   = 'Record a new entry (for money: a reversal) instead of changing history.';
END $$;

-- =====================================================================
-- Staff
-- =====================================================================

-- Staff accounts. Sign-in is password + an SMS code to mobile_e164 (second factor).
-- Roles (staff_role): reception, concierge, finance, manager, owner, admin — see seed.json staff_roles
-- for what each may do. 'admin' is technical (accounts, settings): it never reads member files.
-- An account is closed on the last day of employment, not the day after (is_active = false).
CREATE TABLE staff (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  full_name           text NOT NULL CHECK (length(btrim(full_name)) BETWEEN 2 AND 120),
  email               citext UNIQUE CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  mobile_e164         e164_mobile NOT NULL UNIQUE,
  password_hash       text NOT NULL CHECK (password_hash LIKE '$argon2id$%'),
  password_changed_at timestamptz NOT NULL DEFAULT now(),
  roles               staff_role[] NOT NULL CHECK (cardinality(roles) >= 1),
  is_active           boolean NOT NULL DEFAULT true,
  deactivated_at      timestamptz,
  login_locked_until  timestamptz,
  last_login_at       timestamptz,
  created_by          uuid REFERENCES staff(id),
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (is_active = (deactivated_at IS NULL))
);
CREATE INDEX staff_roles_gin ON staff USING gin (roles);

-- =====================================================================
-- Club configuration
-- =====================================================================

-- Key/value settings; seed.json "settings" lists every key with its default.
-- e.g. booking.horizon_days = 182, wallet.near_floor_ratio = 1.5, concierge.night_window = {"from":"02:00","to":"09:00"}.
CREATE TABLE club_settings (
  key         text PRIMARY KEY CHECK (key ~ '^[a-z0-9_]+(\.[a-z0-9_]+)+$'),
  value       jsonb NOT NULL,
  description text,
  updated_by  uuid REFERENCES staff(id),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION setting_numeric(p_key text, p_default numeric) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE((SELECT (value #>> '{}')::numeric FROM club_settings WHERE key = p_key), p_default)
$$;

-- Club years run Nowruz to Nowruz (Jalali years). Unused charge rolls from one year into the next and is never forfeited.
-- PostgreSQL has no Jalali calendar, so the Gregorian bounds of each year are stored here (seed.json club_years).
-- Rows must exist for every date on which money moves; the carry-over job closes a year.
CREATE TABLE club_years (
  year       smallint PRIMARY KEY CHECK (year BETWEEN 1400 AND 1500),   -- e.g. 1405
  starts_on  date NOT NULL UNIQUE,                                     -- 1 Farvardin, e.g. 2026-03-21
  ends_on    date NOT NULL UNIQUE,                                     -- last day of Esfand, e.g. 2027-03-20
  closed_at  timestamptz,                                              -- set by close_club_year()
  closed_by  uuid REFERENCES staff(id),
  CHECK (ends_on - starts_on BETWEEN 364 AND 365)
);

CREATE FUNCTION club_year_of(d date) RETURNS smallint LANGUAGE sql STABLE AS $$
  SELECT year FROM club_years WHERE d BETWEEN starts_on AND ends_on
$$;

-- Editable bilingual text that is not a list: night auto-reply, private wallet notes, rules intro, etc.
-- Keys used by the backend: concierge.night_reply, concierge.also, concierge.humidor_note, rules.intro,
-- rules.house_line, wallet.floor_near, wallet.floor_below, wallet.roll_note, wallet.guest_note,
-- wallet.top_up_note, home.issue_no (see seed.json content_blocks).
CREATE TABLE content_blocks (
  key         text PRIMARY KEY CHECK (key ~ '^[a-z0-9_]+(\.[a-z0-9_]+)+$'),
  value_fa    text NOT NULL,
  value_en    text NOT NULL,
  description text,
  updated_by  uuid REFERENCES staff(id),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

-- =====================================================================
-- Zones (the 13 spaces of the house, numbered as in the owners' operations app)
-- =====================================================================

-- 1 entrance & valet · 2 threshold & door · 3 reception & waiting bench · 4 restrooms & retouch ·
-- 5 lounge · 6 meeting room behind the hidden door · 7 concierge room · 8 bar & humidor ·
-- 9 art corridor · 10 sushi counter · 11 dining room · 12 terrace / balcony · 13 Japanese garden.
-- app_* columns carry the member-app texts (the "chapters" of the Reserve page).
CREATE TABLE zones (
  id                smallint PRIMARY KEY CHECK (id BETWEEN 1 AND 99),
  key               text NOT NULL UNIQUE CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  name_fa           text NOT NULL,
  name_en           text NOT NULL,
  booking_mode      zone_booking_mode NOT NULL,
  -- Zone 6: bookings carry an opaque reference only — no member, no guest names, no free-text notes.
  is_confidential   boolean NOT NULL DEFAULT false,
  -- One booking per slot whatever the party size (a private room), instead of counting covers.
  exclusive_use     boolean NOT NULL DEFAULT false,
  smoking           smoking_policy NOT NULL DEFAULT 'none',   -- cigars only in 8; smoking only on 12
  is_silent         boolean NOT NULL DEFAULT false,           -- 9: nobody speaks in the art corridor
  physical_capacity smallint CHECK (physical_capacity > 0),   -- PLACEHOLDER figures in seed.json
  app_order         smallint UNIQUE,                          -- order of chapters on the Reserve page
  app_title_fa      text, app_title_en  text,
  app_blurb_fa      text, app_blurb_en  text,
  app_slug_fa       text, app_slug_en   text,                 -- the film slug, e.g. "Int. The lounge — evening"
  app_cta_fa        text, app_cta_en    text,                 -- button label override ("Hold a table")
  image_key         text,                                     -- key into the photograph table of the frontend (SRC)
  is_active         boolean NOT NULL DEFAULT true,
  updated_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (NOT is_confidential OR booking_mode = 'concierge_only'),
  CHECK (app_order IS NULL OR booking_mode IN ('app', 'house_offer')),
  CHECK (booking_mode <> 'app' OR (app_title_fa IS NOT NULL AND app_title_en IS NOT NULL AND app_order IS NOT NULL))
);

-- The slot grid of the app: 12:30, 14:00 (lunch) · 19:30, 20:30, 21:30, 22:30 (dinner).
-- Club hours are 08:00–02:00, so no slot may start between 02:00 and 08:00.
CREATE TABLE time_slots (
  slot_time time(0) PRIMARY KEY CHECK (slot_time >= '08:00' OR slot_time < '02:00'),
  service   meal_service NOT NULL,
  position  smallint NOT NULL UNIQUE
);

-- Booking capacity per zone and slot, in covers (people, the member included).
-- A booking holds party_size covers of its (zone, date, slot). Each slot is counted on its own:
-- a 19:30 table does not consume 20:30 covers (turn times are the maître's decision, see assumptions).
-- Only zones whose booking_mode is 'app' or 'concierge_only' may have rows (trigger below).
CREATE TABLE zone_slots (
  zone_id        smallint NOT NULL REFERENCES zones(id),
  slot_time      time(0)  NOT NULL REFERENCES time_slots(slot_time),
  covers         smallint NOT NULL CHECK (covers >= 0),
  is_placeholder boolean  NOT NULL DEFAULT true,   -- true until the maître confirms the figure
  PRIMARY KEY (zone_id, slot_time)
);

-- Per-date changes: a private event, a closed terrace in bad weather (covers = 0 closes it).
-- A row with slot_time NULL applies to the whole day; a slot-specific row wins over a whole-day row.
CREATE TABLE zone_capacity_overrides (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  zone_id     smallint NOT NULL REFERENCES zones(id),
  on_date     date NOT NULL,
  slot_time   time(0) REFERENCES time_slots(slot_time),
  covers      smallint NOT NULL CHECK (covers >= 0),
  reason      text NOT NULL,
  created_by  uuid REFERENCES staff(id),
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (zone_id, on_date, slot_time)
);

CREATE FUNCTION zone_slots_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (SELECT booking_mode FROM zones WHERE id = NEW.zone_id) NOT IN ('app', 'concierge_only') THEN
    RAISE EXCEPTION 'zone_not_bookable' USING DETAIL = format('zone %s cannot have booking slots', NEW.zone_id);
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER zone_slots_guard BEFORE INSERT OR UPDATE ON zone_slots
  FOR EACH ROW EXECUTE FUNCTION zone_slots_guard();

-- Effective capacity (covers) of one zone/date/slot: slot override > whole-day override > zone_slots > 0.
CREATE FUNCTION zone_slot_capacity(p_zone integer, p_date date, p_time time) RETURNS integer
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(
    (SELECT covers FROM zone_capacity_overrides WHERE zone_id = p_zone AND on_date = p_date AND slot_time = p_time),
    (SELECT covers FROM zone_capacity_overrides WHERE zone_id = p_zone AND on_date = p_date AND slot_time IS NULL),
    (SELECT covers FROM zone_slots WHERE zone_id = p_zone AND slot_time = p_time),
    0)::integer
$$;

-- =====================================================================
-- Membership requests (public form, no account)
-- =====================================================================

-- Reference numbers look like TV-123456 (shown on the "Your request is sealed" page).
-- status_token_hash: the API returns a random status token once, at creation; GET /v1/applications/{reference}
-- requires it, so six-digit references cannot be enumerated.
-- The applicant only ever sees application_public_status (below): accepted/declined stay "under_review"
-- until the committee's answer has been given by phone (communicated_at). No reason is ever stored for the applicant.
CREATE TABLE applications (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference          text NOT NULL UNIQUE CHECK (reference ~ '^TV-[0-9]{6}$'),
  status_token_hash  bytea NOT NULL CHECK (length(status_token_hash) = 32),
  status             application_status NOT NULL DEFAULT 'received',
  field              application_field,                         -- step I, may be left unchosen
  interests          application_interest[] NOT NULL DEFAULT '{}', -- step II, any number
  how_found          application_how,                           -- step III, may be left unchosen
  full_name          text NOT NULL CHECK (length(btrim(full_name)) BETWEEN 2 AND 120),
  mobile_e164        e164_mobile NOT NULL,
  email              citext NOT NULL CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  date_of_birth      date NOT NULL CHECK (date_of_birth > DATE '1900-01-01'),
  city               text NOT NULL CHECK (length(btrim(city)) BETWEEN 2 AND 80),
  linkedin_url       text CHECK (linkedin_url ~* '^https://([a-z]{2,3}\.)?linkedin\.com/'),
  instagram_handle   text CHECK (instagram_handle ~ '^[A-Za-z0-9._]{1,30}$'),
  referrer_name      text CHECK (length(referrer_name) <= 120),   -- optional, as typed by the applicant
  referrer_member_id uuid,                                        -- set by staff (FK added after members)
  language           lang NOT NULL DEFAULT 'fa',
  accepted_rules_at  timestamptz NOT NULL,                        -- "By sending, you accept the house rules and the privacy policy"
  committee_note     text,                                        -- staff only; never shown to the applicant
  decided_by         uuid REFERENCES staff(id),
  decided_at         timestamptz,
  communicated_at    timestamptz,                                 -- the answer was given by phone
  member_id          uuid,                                        -- the member created from it (FK added after members)
  created_ip         inet,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  CHECK (cardinality(interests) <= 7),
  CHECK (status NOT IN ('accepted', 'declined') OR decided_at IS NOT NULL),
  -- No one under fifteen is admitted, in any room; an applicant younger than that is not accepted either.
  CHECK (date_of_birth <= ((created_at AT TIME ZONE 'Asia/Tehran')::date - INTERVAL '15 years')::date)
);
CREATE INDEX applications_status_created ON applications (status, created_at DESC);
CREATE INDEX applications_mobile ON applications (mobile_e164);

CREATE VIEW application_public_status AS
SELECT a.id,
       a.reference,
       CASE WHEN a.status IN ('accepted', 'declined') AND a.communicated_at IS NULL
            THEN 'under_review'::application_status ELSE a.status END AS public_status,
       a.created_at AS submitted_at,
       a.updated_at
FROM applications a;

-- =====================================================================
-- Members
-- =====================================================================

-- A member signs in with a username + password. The username may be any one of:
--   mobile_e164 (typed as 0912…, 912…, +98912…, 0098912…), email, national_id (10 digits), member_no (≤ 8 digits).
-- Resolution order in the API: contains '@' → email; +/00 prefix or 0/98 + 9xxxxxxxxx → mobile;
-- exactly 10 digits → national_id first, then (if it starts with 9) the +98 mobile; ≤ 8 digits → member_no.
-- password_hash is Argon2id (PHC string). It is NULL for a new member until the first password is chosen:
-- staff create the member, the member signs in once with an SMS code, then sets a password from Account.
-- There is no credit line or debt anywhere on a member: see ledger_entries.
CREATE TABLE members (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_no               integer NOT NULL UNIQUE CHECK (member_no BETWEEN 1 AND 99999999),  -- shown as "Nº 001"
  given_name_fa           text NOT NULL,
  family_name_fa          text NOT NULL,
  given_name_en           text NOT NULL,
  family_name_en          text NOT NULL,
  tier                    member_tier NOT NULL DEFAULT 'member',
  status                  member_status NOT NULL DEFAULT 'active',
  status_reason           text,                         -- staff only
  status_changed_at       timestamptz,
  member_since            date NOT NULL DEFAULT tehran_today(),
  language                lang NOT NULL DEFAULT 'fa',
  mobile_e164             e164_mobile NOT NULL UNIQUE,  -- OTP sign-in and SMS go here; changed only after an in-person check
  email                   citext UNIQUE CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  national_id             text UNIQUE CHECK (national_id ~ '^[0-9]{10}$'),   -- کد ملی; checksum validated by the API
  date_of_birth           date,
  password_hash           text CHECK (password_hash IS NULL OR password_hash LIKE '$argon2id$%'),
  password_changed_at     timestamptz,
  must_set_password       boolean NOT NULL DEFAULT false,   -- set by staff after an in-person recovery
  login_locked_until      timestamptz,                      -- incremental delay after repeated failures
  charge_floor_toman      toman NOT NULL,                   -- the floor of the prepaid charge, per member
  introduced_by_member_id uuid REFERENCES members(id),
  seconded_by_member_id   uuid REFERENCES members(id),
  application_id          uuid UNIQUE REFERENCES applications(id),
  expelled_at             timestamptz,
  created_by              uuid REFERENCES staff(id),
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CHECK ((status = 'expelled') = (expelled_at IS NOT NULL)),
  CHECK (introduced_by_member_id IS DISTINCT FROM id AND seconded_by_member_id IS DISTINCT FROM id)
);
CREATE INDEX members_status ON members (status);

ALTER TABLE applications
  ADD CONSTRAINT applications_referrer_member_fk FOREIGN KEY (referrer_member_id) REFERENCES members(id),
  ADD CONSTRAINT applications_member_fk          FOREIGN KEY (member_id)          REFERENCES members(id);

-- =====================================================================
-- Authentication
-- =====================================================================

-- Sessions live in an HttpOnly; Secure; SameSite=Lax cookie (member: vault_session, staff: vault_staff_session).
-- The cookie holds a random 32-byte token; only its SHA-256 is stored here.
-- Logout revokes one row; logout-all, a password reset or change, and a status change revoke all of a member's rows.
CREATE TABLE sessions (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_hash     bytea NOT NULL UNIQUE CHECK (length(token_hash) = 32),
  subject        session_subject NOT NULL,
  member_id      uuid REFERENCES members(id),
  staff_id       uuid REFERENCES staff(id),
  auth_method    auth_method NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  last_seen_at   timestamptz NOT NULL DEFAULT now(),
  expires_at     timestamptz NOT NULL,
  revoked_at     timestamptz,
  revoked_reason text CHECK (revoked_reason IN ('logout', 'logout_all', 'password_reset', 'password_change',
                                                'staff_action', 'member_status', 'staff_deactivated')),
  ip             inet,
  user_agent     text,
  CHECK ((subject = 'member' AND member_id IS NOT NULL AND staff_id IS NULL)
      OR (subject = 'staff'  AND staff_id IS NOT NULL AND member_id IS NULL)),
  CHECK ((auth_method = 'staff_password_sms') = (subject = 'staff')),
  CHECK (expires_at > created_at),
  CHECK ((revoked_at IS NULL) = (revoked_reason IS NULL))
);
CREATE INDEX sessions_member_live ON sessions (member_id) WHERE revoked_at IS NULL;
CREATE INDEX sessions_staff_live  ON sessions (staff_id)  WHERE revoked_at IS NULL;
CREATE INDEX sessions_expires     ON sessions (expires_at);

-- One-time codes: 4 digits, valid 2 minutes, at most 5 attempts, a resend only after 30 s.
-- The row id is the challenge_id handed to the client. The code is never stored: code_hash = HMAC-SHA256(server pepper,
-- id || code). destination_hash = HMAC of the normalised mobile/email, used for per-number rate limits.
-- Decoys: when a username or mobile is not on file the API still creates a row (is_decoy, nothing is sent) and
-- answers exactly as for a real one, so responses never reveal whether someone is a member.
-- Email is only used for password resets; staff_mfa codes are SMS to the staff member's mobile.
CREATE TABLE otp_codes (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  purpose            otp_purpose NOT NULL,
  channel            otp_channel NOT NULL,
  member_id          uuid REFERENCES members(id),
  staff_id           uuid REFERENCES staff(id),
  is_decoy           boolean NOT NULL DEFAULT false,
  destination_hash   bytea NOT NULL CHECK (length(destination_hash) = 32),
  destination_masked text NOT NULL,                      -- '+98 9•• ••• 6789' or 'ar•••@example.com'
  code_hash          bytea NOT NULL CHECK (length(code_hash) = 32),
  attempts           smallint NOT NULL DEFAULT 0,
  max_attempts       smallint NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 10),
  created_at         timestamptz NOT NULL DEFAULT now(),
  expires_at         timestamptz NOT NULL,              -- created_at + 2 minutes
  resend_after       timestamptz NOT NULL,              -- created_at + 30 seconds
  consumed_at        timestamptz,
  superseded_by      uuid REFERENCES otp_codes(id),     -- a resend invalidates the previous code
  issued_by_staff_id uuid REFERENCES staff(id),         -- set_password codes sent by reception after an in-person check
  created_ip         inet,
  CHECK (attempts BETWEEN 0 AND max_attempts),
  CHECK (expires_at > created_at AND expires_at <= created_at + INTERVAL '10 minutes'),
  CHECK (resend_after >= created_at),
  CHECK (is_decoy = (member_id IS NULL AND staff_id IS NULL)),
  CHECK (staff_id IS NULL OR purpose = 'staff_mfa'),
  CHECK (purpose <> 'staff_mfa' OR member_id IS NULL),
  CHECK (channel = 'sms' OR purpose = 'password_reset'),
  CHECK (issued_by_staff_id IS NULL OR purpose = 'set_password')
);
CREATE INDEX otp_codes_destination_recent ON otp_codes (destination_hash, created_at DESC);
CREATE INDEX otp_codes_ip_recent          ON otp_codes (created_ip, created_at DESC);

-- After a password-reset code is verified the member receives a short-lived reset token (10 minutes, single use).
-- Using it sets the new password and revokes every other session of the member.
CREATE TABLE password_reset_tokens (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id   uuid NOT NULL REFERENCES members(id),
  otp_id      uuid NOT NULL UNIQUE REFERENCES otp_codes(id),
  token_hash  bytea NOT NULL UNIQUE CHECK (length(token_hash) = 32),
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  used_at     timestamptz,
  created_ip  inet,
  CHECK (expires_at > created_at AND expires_at <= created_at + INTERVAL '30 minutes')
);

-- Every authentication attempt, successful or not. Drives rate limits and the incremental delay:
-- per identifier (identifier_hash) and per IP. Raw usernames are never stored, only an HMAC.
CREATE TABLE login_attempts (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at              timestamptz NOT NULL DEFAULT now(),
  event           auth_event NOT NULL,
  identifier_kind text CHECK (identifier_kind IN ('mobile', 'email', 'national_id', 'member_no')),
  identifier_hash bytea CHECK (length(identifier_hash) = 32),
  member_id       uuid REFERENCES members(id),
  staff_id        uuid REFERENCES staff(id),
  ip              inet NOT NULL,
  user_agent      text,
  success         boolean NOT NULL,
  failure_code    text
);
CREATE INDEX login_attempts_identifier_recent ON login_attempts (identifier_hash, at DESC);
CREATE INDEX login_attempts_ip_recent         ON login_attempts (ip, at DESC);

-- =====================================================================
-- Notifications
-- =====================================================================

-- Three switches on the Account page (bookings, events, concierge replies) and two channels.
-- SMS is the primary channel for anything critical; Web Push (FCM is unreliable in Iran) is secondary.
-- Sign-in and reset codes ('account' category) are always sent by SMS whatever these switches say.
CREATE TABLE notification_prefs (
  member_id    uuid PRIMARY KEY REFERENCES members(id) ON DELETE CASCADE,
  bookings     boolean NOT NULL DEFAULT true,
  events       boolean NOT NULL DEFAULT true,
  concierge    boolean NOT NULL DEFAULT true,
  channel_sms  boolean NOT NULL DEFAULT true,
  channel_push boolean NOT NULL DEFAULT true,
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE push_subscriptions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id       uuid NOT NULL REFERENCES members(id) ON DELETE CASCADE,
  endpoint        text NOT NULL UNIQUE CHECK (endpoint ~ '^https://'),
  p256dh          text NOT NULL,
  auth_secret     text NOT NULL,
  user_agent      text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  last_success_at timestamptz,
  failure_count   smallint NOT NULL DEFAULT 0,
  revoked_at      timestamptz
);
CREATE INDEX push_subscriptions_member ON push_subscriptions (member_id) WHERE revoked_at IS NULL;

-- Outbox read by the sender worker (SMS provider such as Kavenegar/SMS.ir, Web Push, email).
-- channel NULL = the worker chooses from notification_prefs. Templates are keyed, e.g. 'booking.held',
-- 'concierge.reply', 'event.waitlist_promoted', 'application.received'.
CREATE TABLE notification_outbox (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id     uuid NOT NULL REFERENCES members(id),
  category      notification_category NOT NULL,
  channel       notification_channel,
  template_key  text NOT NULL,
  payload       jsonb NOT NULL DEFAULT '{}',
  state         notification_state NOT NULL DEFAULT 'queued',
  attempts      smallint NOT NULL DEFAULT 0,
  last_error    text,
  scheduled_for timestamptz NOT NULL DEFAULT now(),
  sent_at       timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX notification_outbox_due ON notification_outbox (scheduled_for) WHERE state = 'queued';

-- =====================================================================
-- Guests
-- =====================================================================

-- A member's guests. A guest has no file and no account: a name on the host's own list, and the nights
-- they were invited (guest_invitations) — nothing else is kept. Guests never pay.
-- is_regular = shown under "Your regular guests"; "Remove" sets it to false (history is kept for the rule below).
-- An unnamed guest is never told whether the member is inside: the door works only from named guests.
CREATE TABLE guests (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id  uuid NOT NULL REFERENCES members(id),
  full_name  text NOT NULL CHECK (length(btrim(full_name)) BETWEEN 2 AND 120),
  is_regular boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX guests_member ON guests (member_id);

-- =====================================================================
-- Home content (managed by staff)
-- =====================================================================

-- "Tonight's feature" — the chef's table: dining room (zone 11), 20:30, eight seats.
-- Bookings made from the feature carry feature_id and count against `seats` (the chef's table is its own table;
-- it does not use the dining room's ordinary covers).
CREATE TABLE home_features (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  starts_on    date NOT NULL,
  ends_on      date NOT NULL,
  zone_id      smallint NOT NULL,
  slot_time    time(0) NOT NULL,
  seats        smallint NOT NULL CHECK (seats BETWEEN 1 AND 200),
  title_fa     text NOT NULL, title_en   text NOT NULL,
  deck_fa      text NOT NULL, deck_en    text NOT NULL,
  cta_fa       text NOT NULL, cta_en     text NOT NULL,
  caption_fa   text,          caption_en text,
  image_key    text NOT NULL,
  is_published boolean NOT NULL DEFAULT false,
  created_by   uuid REFERENCES staff(id),
  updated_by   uuid REFERENCES staff(id),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (zone_id, slot_time) REFERENCES zone_slots(zone_id, slot_time),
  CHECK (ends_on >= starts_on),
  -- at most one published feature on any day
  EXCLUDE USING gist (daterange(starts_on, ends_on, '[]') WITH &&) WHERE (is_published)
);

-- "In this issue": stories on the cover. link says where the story's button goes
-- (the prototype: Art → events, Kitchen → the feature, Members → the lounge).
CREATE TABLE home_stories (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  position     smallint NOT NULL,
  kicker_fa    text NOT NULL, kicker_en text NOT NULL,
  title_fa     text NOT NULL, title_en  text NOT NULL,
  dek_fa       text NOT NULL, dek_en    text NOT NULL,
  body_fa      text,          body_en   text,
  image_key    text NOT NULL,
  link         story_link NOT NULL DEFAULT 'none',
  link_zone_id smallint REFERENCES zones(id),
  link_topic   concierge_topic,
  is_published boolean NOT NULL DEFAULT false,
  starts_on    date,
  ends_on      date,
  created_by   uuid REFERENCES staff(id),
  updated_by   uuid REFERENCES staff(id),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  CHECK ((link = 'zone') = (link_zone_id IS NOT NULL)),
  CHECK ((link = 'concierge_topic') = (link_topic IS NOT NULL)),
  CHECK (ends_on IS NULL OR starts_on IS NULL OR ends_on >= starts_on)
);
CREATE INDEX home_stories_published ON home_stories (position) WHERE is_published;

-- House rules, fa/en, in order (intro and house line live in content_blocks rules.intro / rules.house_line).
CREATE TABLE house_rules (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  key          text NOT NULL UNIQUE CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  position     smallint NOT NULL,
  title_fa     text NOT NULL, title_en text NOT NULL,
  body_fa      text NOT NULL, body_en  text NOT NULL,
  is_published boolean NOT NULL DEFAULT true,
  updated_by   uuid REFERENCES staff(id),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT house_rules_position_key UNIQUE (position) DEFERRABLE INITIALLY DEFERRED
);

-- =====================================================================
-- Bookings
-- =====================================================================

-- A held table. Rules enforced by bookings_guard():
--   * only zones with booking_mode 'app' (member or staff) or 'concierge_only' (staff/concierge channel only);
--     zone 13 and the operational zones can never be booked;
--   * capacity per zone/date/slot in covers (zone_slot_capacity); exclusive zones take one booking per slot;
--     feature bookings count against home_features.seats; over capacity raises 'slot_full' (API: 409);
--   * dates from today up to booking.horizon_days (182) ahead, Asia/Tehran; not a slot that has already started;
--   * party_size 1–8, the member included; the member must be active;
--   * confidential zone (6): member_id NULL, opaque_ref set, no guests, no staff_note. The link between the member
--     and the room lives only in concierge_requests.booking_id (concierge-only data).
-- Under-15s are never admitted: by booking, the member confirms every guest is fifteen or older (house rule);
-- the door enforces it. Guests are named in advance through booking_guests.
CREATE TABLE bookings (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id           uuid REFERENCES members(id),
  opaque_ref          text UNIQUE CHECK (opaque_ref ~ '^Z[0-9]{1,2}-[A-HJ-NP-Z2-9]{6}$'),   -- e.g. Z6-7KQ3MD
  zone_id             smallint NOT NULL,
  booking_date        date NOT NULL,
  slot_time           time(0) NOT NULL,
  party_size          smallint NOT NULL CHECK (party_size BETWEEN 1 AND 8),
  feature_id          uuid REFERENCES home_features(id),
  status              booking_status NOT NULL DEFAULT 'held',
  channel             booking_channel NOT NULL,
  staff_note          text CHECK (length(staff_note) <= 500),
  created_by_staff_id uuid REFERENCES staff(id),
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  cancelled_at        timestamptz,
  cancelled_by        cancel_actor,
  cancel_reason       text,
  FOREIGN KEY (zone_id, slot_time) REFERENCES zone_slots(zone_id, slot_time),
  CHECK ((member_id IS NULL) <> (opaque_ref IS NULL)),
  CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL)),
  CHECK ((channel = 'app') = (created_by_staff_id IS NULL))
);
CREATE INDEX bookings_slot_live      ON bookings (zone_id, booking_date, slot_time) WHERE status IN ('held', 'seated');
CREATE INDEX bookings_member_date    ON bookings (member_id, booking_date, slot_time);
CREATE INDEX bookings_feature_live   ON bookings (feature_id, booking_date) WHERE feature_id IS NOT NULL AND status IN ('held', 'seated');
CREATE INDEX bookings_date           ON bookings (booking_date);

CREATE FUNCTION bookings_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  z        zones%ROWTYPE;
  f        home_features%ROWTYPE;
  cap      integer;
  used     integer;
  horizon  integer := setting_numeric('booking.horizon_days', 182)::integer;
  today    date    := tehran_today();
BEGIN
  SELECT * INTO z FROM zones WHERE id = NEW.zone_id;

  IF z.booking_mode IN ('house_offer', 'not_bookable') OR NOT z.is_active THEN
    RAISE EXCEPTION 'zone_not_bookable' USING DETAIL = format('zone %s', NEW.zone_id);
  END IF;
  IF z.booking_mode = 'concierge_only' AND NEW.channel = 'app' THEN
    RAISE EXCEPTION 'zone_concierge_only' USING DETAIL = format('zone %s is arranged by the concierge', NEW.zone_id);
  END IF;

  -- Room 6: anonymity is structural, not a convention.
  IF z.is_confidential THEN
    IF NEW.opaque_ref IS NULL OR NEW.member_id IS NOT NULL THEN
      RAISE EXCEPTION 'confidential_zone' USING DETAIL = 'zone 6 bookings carry an opaque reference only';
    END IF;
    IF NEW.staff_note IS NOT NULL THEN
      RAISE EXCEPTION 'confidential_zone' USING DETAIL = 'no free text on zone 6 bookings';
    END IF;
  ELSIF NEW.opaque_ref IS NOT NULL THEN
    RAISE EXCEPTION 'confidential_zone' USING DETAIL = 'opaque references are only for confidential zones';
  END IF;

  -- Cancelled, completed and no-show rows hold no covers.
  IF NEW.status NOT IN ('held', 'seated') THEN
    RETURN NEW;
  END IF;

  -- An update that does not take more room needs no capacity check.
  IF TG_OP = 'UPDATE' AND OLD.status IN ('held', 'seated')
     AND NEW.zone_id = OLD.zone_id AND NEW.booking_date = OLD.booking_date AND NEW.slot_time = OLD.slot_time
     AND NEW.feature_id IS NOT DISTINCT FROM OLD.feature_id AND NEW.party_size <= OLD.party_size THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' OR NEW.booking_date <> OLD.booking_date OR NEW.slot_time <> OLD.slot_time THEN
    IF NEW.booking_date < today OR NEW.booking_date > today + horizon THEN
      RAISE EXCEPTION 'outside_booking_horizon' USING DETAIL = format('%s is not within today … +%s days', NEW.booking_date, horizon);
    END IF;
    IF NEW.booking_date = today AND NEW.slot_time <= tehran_now()::time THEN
      RAISE EXCEPTION 'slot_in_past';
    END IF;
  END IF;

  IF NEW.member_id IS NOT NULL AND (SELECT status FROM members WHERE id = NEW.member_id) <> 'active' THEN
    RAISE EXCEPTION 'member_inactive';
  END IF;

  -- Serialise every writer of this zone/slot so two members cannot take the last covers at once.
  PERFORM 1 FROM zone_slots WHERE zone_id = NEW.zone_id AND slot_time = NEW.slot_time FOR UPDATE;

  IF NEW.feature_id IS NOT NULL THEN
    SELECT * INTO f FROM home_features WHERE id = NEW.feature_id FOR UPDATE;
    IF NOT f.is_published OR NEW.booking_date NOT BETWEEN f.starts_on AND f.ends_on
       OR NEW.zone_id <> f.zone_id OR NEW.slot_time <> f.slot_time THEN
      RAISE EXCEPTION 'feature_mismatch';
    END IF;
    SELECT COALESCE(SUM(party_size), 0) INTO used
      FROM bookings
     WHERE feature_id = NEW.feature_id AND booking_date = NEW.booking_date
       AND status IN ('held', 'seated') AND id <> NEW.id;
    cap := f.seats;
  ELSE
    cap := zone_slot_capacity(NEW.zone_id, NEW.booking_date, NEW.slot_time);
    IF z.exclusive_use THEN
      IF NEW.party_size > cap OR EXISTS (
           SELECT 1 FROM bookings
            WHERE zone_id = NEW.zone_id AND booking_date = NEW.booking_date AND slot_time = NEW.slot_time
              AND status IN ('held', 'seated') AND id <> NEW.id) THEN
        RAISE EXCEPTION 'slot_full';
      END IF;
      RETURN NEW;
    END IF;
    SELECT COALESCE(SUM(party_size), 0) INTO used
      FROM bookings
     WHERE zone_id = NEW.zone_id AND booking_date = NEW.booking_date AND slot_time = NEW.slot_time
       AND feature_id IS NULL AND status IN ('held', 'seated') AND id <> NEW.id;
  END IF;

  IF used + NEW.party_size > cap THEN
    RAISE EXCEPTION 'slot_full' USING DETAIL = format('%s of %s covers taken', used, cap);
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER bookings_guard BEFORE INSERT OR UPDATE ON bookings
  FOR EACH ROW EXECUTE FUNCTION bookings_guard();

-- Guests named on a booking (up to party_size − 1, all from the host's own list; never on confidential zones).
CREATE TABLE booking_guests (
  booking_id uuid NOT NULL REFERENCES bookings(id) ON DELETE CASCADE,
  guest_id   uuid NOT NULL REFERENCES guests(id),
  PRIMARY KEY (booking_id, guest_id)
);

-- Availability for the Reserve page: one row per date and slot with status
-- 'available' | 'full' | 'closed' | 'past'. Counts are never exposed to members.
CREATE FUNCTION zone_availability(p_zone integer, p_from date, p_to date, p_party integer DEFAULT 1)
RETURNS TABLE (on_date date, slot_time time, status text)
LANGUAGE sql STABLE AS $$
  WITH z AS (
    SELECT id, exclusive_use FROM zones WHERE id = p_zone
  ), grid AS (
    SELECT p_from + i AS on_date, s.slot_time
      FROM generate_series(0, p_to - p_from) AS i
      CROSS JOIN zone_slots s
     WHERE s.zone_id = p_zone
  ), load AS (
    SELECT g.on_date, g.slot_time,
           zone_slot_capacity(p_zone, g.on_date, g.slot_time) AS cap,
           COALESCE(SUM(b.party_size), 0) AS used,
           COUNT(b.id) AS n
      FROM grid g
      LEFT JOIN bookings b
        ON b.zone_id = p_zone AND b.booking_date = g.on_date AND b.slot_time = g.slot_time
       AND b.feature_id IS NULL AND b.status IN ('held', 'seated')
     GROUP BY g.on_date, g.slot_time
  )
  SELECT l.on_date, l.slot_time,
         CASE
           WHEN l.on_date < tehran_today()
             OR (l.on_date = tehran_today() AND l.slot_time <= tehran_now()::time)       THEN 'past'
           WHEN l.on_date > tehran_today() + setting_numeric('booking.horizon_days', 182)::integer
             OR l.cap = 0                                                                THEN 'closed'
           WHEN (SELECT exclusive_use FROM z) AND (l.n > 0 OR p_party > l.cap)           THEN 'full'
           WHEN NOT (SELECT exclusive_use FROM z) AND l.used + p_party > l.cap           THEN 'full'
           ELSE 'available'
         END
    FROM load l
   ORDER BY l.on_date, l.slot_time
$$;

-- =====================================================================
-- Events
-- =====================================================================

-- Seats are limited (capacity counts the member and their extra guests). RSVP with up to two extra guests
-- (max_extra_guests, 0 for members-only evenings). A full event puts new RSVPs on the waitlist.
-- Members may change or cancel until rsvp_deadline (checked by the API; staff may act after it).
CREATE TABLE events (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug             text NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  kind             event_kind NOT NULL,
  status           event_status NOT NULL DEFAULT 'draft',
  title_fa         text NOT NULL, title_en text NOT NULL,
  zone_id          smallint NOT NULL REFERENCES zones(id),     -- where it happens
  place_fa         text,          place_en text,               -- label override; default is the zone's app title or name
  starts_on        date NOT NULL,
  starts_at        time(0) NOT NULL,
  ends_at          time(0),
  description_fa   text NOT NULL, description_en text NOT NULL,
  pull_quote_fa    text,          pull_quote_en  text,
  image_key        text,
  image_aspect     text CHECK (image_aspect ~ '^[1-9][0-9]?/[1-9][0-9]?$'),   -- '4/3', '3/4', '4/5'
  capacity         smallint NOT NULL CHECK (capacity > 0),
  max_extra_guests smallint NOT NULL DEFAULT 2 CHECK (max_extra_guests BETWEEN 0 AND 2),
  members_only     boolean NOT NULL DEFAULT false,
  rsvp_deadline    timestamptz NOT NULL,
  published_at     timestamptz,
  cancelled_at     timestamptz,
  created_by       uuid REFERENCES staff(id),
  updated_by       uuid REFERENCES staff(id),
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (NOT members_only OR max_extra_guests = 0),
  CHECK (status = 'draft' OR published_at IS NOT NULL),
  CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL)),
  CHECK (rsvp_deadline <= ((starts_on + starts_at) AT TIME ZONE 'Asia/Tehran'))
);
CREATE INDEX events_upcoming ON events (starts_on) WHERE status = 'published';

-- A zone used by an event can be closed to ordinary bookings with zone_capacity_overrides (reason = the event).

CREATE TABLE event_rsvps (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_id      uuid NOT NULL REFERENCES events(id),
  member_id     uuid NOT NULL REFERENCES members(id),
  status        rsvp_status NOT NULL,
  extra_guests  smallint NOT NULL DEFAULT 0 CHECK (extra_guests BETWEEN 0 AND 2),
  waitlisted_at timestamptz,                 -- queue order; kept after promotion for history
  promoted_at   timestamptz,
  cancelled_at  timestamptz,
  cancelled_by  cancel_actor,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (event_id, member_id),
  CHECK (status <> 'waitlisted' OR waitlisted_at IS NOT NULL),
  CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL))
);
CREATE INDEX event_rsvps_queue ON event_rsvps (event_id, waitlisted_at) WHERE status = 'waitlisted';
CREATE INDEX event_rsvps_member ON event_rsvps (member_id);

-- Named extra guests of an RSVP (optional; at most extra_guests of them).
CREATE TABLE event_rsvp_guests (
  rsvp_id  uuid NOT NULL REFERENCES event_rsvps(id) ON DELETE CASCADE,
  guest_id uuid NOT NULL REFERENCES guests(id),
  PRIMARY KEY (rsvp_id, guest_id)
);

CREATE VIEW event_seats AS
SELECT e.id AS event_id,
       e.capacity,
       COALESCE(SUM(1 + r.extra_guests) FILTER (WHERE r.status = 'going'), 0)                           AS seats_taken,
       GREATEST(e.capacity - COALESCE(SUM(1 + r.extra_guests) FILTER (WHERE r.status = 'going'), 0), 0) AS seats_left,
       COUNT(r.id) FILTER (WHERE r.status = 'waitlisted')                                                AS waitlist_count
  FROM events e
  LEFT JOIN event_rsvps r ON r.event_id = e.id
 GROUP BY e.id, e.capacity;

-- Seats: a new RSVP that does not fit becomes 'waitlisted' (not an error); a going member asking for more
-- extra guests than there are seats gets 'not_enough_seats' (API: 409). Waitlisted rows are promoted only by
-- promote_event_waitlist(), in queue order.
CREATE FUNCTION event_rsvps_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  e     events%ROWTYPE;
  taken integer;
BEGIN
  SELECT * INTO e FROM events WHERE id = NEW.event_id FOR UPDATE;   -- serialise seat accounting per event

  IF NEW.status <> 'cancelled' AND e.status <> 'published' THEN
    RAISE EXCEPTION 'event_not_open';
  END IF;
  IF NEW.extra_guests > e.max_extra_guests THEN
    RAISE EXCEPTION 'too_many_extra_guests' USING DETAIL = format('at most %s', e.max_extra_guests);
  END IF;

  IF NEW.status = 'going' THEN
    SELECT COALESCE(SUM(1 + extra_guests), 0) INTO taken
      FROM event_rsvps WHERE event_id = NEW.event_id AND status = 'going' AND id <> NEW.id;
    IF taken + 1 + NEW.extra_guests > e.capacity THEN
      IF TG_OP = 'INSERT' OR OLD.status = 'cancelled' THEN
        NEW.status := 'waitlisted';                     -- full: join the queue
      ELSIF OLD.status = 'waitlisted' THEN
        NEW.status := 'waitlisted';                     -- a promotion that no longer fits stays queued
      ELSE
        RAISE EXCEPTION 'not_enough_seats' USING DETAIL = format('%s of %s seats taken', taken, e.capacity);
      END IF;
    END IF;
  END IF;

  IF NEW.status = 'waitlisted' THEN
    NEW.waitlisted_at := CASE WHEN TG_OP = 'UPDATE' AND OLD.status = 'waitlisted' THEN OLD.waitlisted_at ELSE now() END;
  END IF;
  IF NEW.status = 'cancelled' THEN
    NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
    NEW.cancelled_by := COALESCE(NEW.cancelled_by, 'member');
  ELSE
    NEW.cancelled_at := NULL;
    NEW.cancelled_by := NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER event_rsvps_guard BEFORE INSERT OR UPDATE ON event_rsvps
  FOR EACH ROW EXECUTE FUNCTION event_rsvps_guard();

-- Fill freed seats from the waitlist, first come first served, skipping a party that does not fit.
-- Each promoted member gets a notification (outbox template 'event.waitlist_promoted').
CREATE FUNCTION promote_event_waitlist(p_event uuid) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  e        events%ROWTYPE;
  r        record;
  taken    integer;
  promoted integer := 0;
BEGIN
  SELECT * INTO e FROM events WHERE id = p_event FOR UPDATE;
  IF e.status <> 'published' THEN
    RETURN 0;
  END IF;
  SELECT COALESCE(SUM(1 + extra_guests), 0) INTO taken FROM event_rsvps WHERE event_id = p_event AND status = 'going';
  FOR r IN SELECT id, member_id, extra_guests FROM event_rsvps
            WHERE event_id = p_event AND status = 'waitlisted'
            ORDER BY waitlisted_at, id LOOP
    EXIT WHEN taken >= e.capacity;
    IF taken + 1 + r.extra_guests <= e.capacity THEN
      UPDATE event_rsvps SET status = 'going', promoted_at = now() WHERE id = r.id;
      taken    := taken + 1 + r.extra_guests;
      promoted := promoted + 1;
      INSERT INTO notification_outbox (member_id, category, template_key, payload)
      VALUES (r.member_id, 'events', 'event.waitlist_promoted', jsonb_build_object('event_id', p_event));
    END IF;
  END LOOP;
  RETURN promoted;
END $$;

CREATE FUNCTION event_rsvps_after() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.status = 'going' AND (NEW.status <> 'going' OR NEW.extra_guests < OLD.extra_guests) THEN
    PERFORM promote_event_waitlist(NEW.event_id);
  END IF;
  -- a cancelled RSVP no longer counts as an invitation of its guests
  IF NEW.status = 'cancelled' AND OLD.status <> 'cancelled' THEN
    DELETE FROM guest_invitations WHERE event_rsvp_id = NEW.id;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER event_rsvps_after AFTER UPDATE ON event_rsvps
  FOR EACH ROW EXECUTE FUNCTION event_rsvps_after();

CREATE FUNCTION events_after_capacity() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.capacity > OLD.capacity OR (NEW.status = 'published' AND OLD.status = 'draft') THEN
    PERFORM promote_event_waitlist(NEW.id);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER events_after_capacity AFTER UPDATE OF capacity, status ON events
  FOR EACH ROW EXECUTE FUNCTION events_after_capacity();

-- =====================================================================
-- Guest invitations and the potential-members list (staff only, confidential)
-- =====================================================================

-- One row per night a guest was named by their host (booking, event RSVP, or recorded at the door).
-- Removed again if that booking/RSVP is cancelled. Zone 6 guests are never named, so never counted.
CREATE TABLE guest_invitations (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  guest_id             uuid NOT NULL REFERENCES guests(id),
  invited_for          date NOT NULL,
  source               guest_invitation_source NOT NULL,
  booking_id           uuid REFERENCES bookings(id) ON DELETE CASCADE,
  event_rsvp_id        uuid REFERENCES event_rsvps(id) ON DELETE CASCADE,
  recorded_by_staff_id uuid REFERENCES staff(id),
  created_at           timestamptz NOT NULL DEFAULT now(),
  CHECK ((source = 'booking') = (booking_id IS NOT NULL)),
  CHECK ((source = 'event') = (event_rsvp_id IS NOT NULL)),
  CHECK (source NOT IN ('door', 'staff') OR recorded_by_staff_id IS NOT NULL),
  UNIQUE NULLS NOT DISTINCT (guest_id, invited_for, source, booking_id, event_rsvp_id)
);
CREATE INDEX guest_invitations_guest ON guest_invitations (guest_id, invited_for);

-- A guest invited more than twice by the same member (guests.potential_after_invitations = 2, counted in distinct
-- nights) is placed here, quietly. Nobody tells the guest or the host. Visible to manager and owner only.
CREATE TABLE potential_members (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  guest_id         uuid NOT NULL UNIQUE REFERENCES guests(id),
  host_member_id   uuid NOT NULL REFERENCES members(id),
  invitation_count integer NOT NULL CHECK (invitation_count > 0),
  first_invited_on date NOT NULL,
  last_invited_on  date NOT NULL,
  flagged_at       timestamptz NOT NULL DEFAULT now(),
  status           potential_status NOT NULL DEFAULT 'watching',
  note             text,
  reviewed_by      uuid REFERENCES staff(id),
  reviewed_at      timestamptz,
  updated_at       timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION guest_invitations_flag() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  threshold integer := setting_numeric('guests.potential_after_invitations', 2)::integer;
  host      uuid;
  n         integer;
  first_on  date;
  last_on   date;
BEGIN
  SELECT member_id INTO host FROM guests WHERE id = NEW.guest_id;
  SELECT count(DISTINCT invited_for), min(invited_for), max(invited_for)
    INTO n, first_on, last_on
    FROM guest_invitations WHERE guest_id = NEW.guest_id;
  IF n > threshold THEN
    INSERT INTO potential_members (guest_id, host_member_id, invitation_count, first_invited_on, last_invited_on)
    VALUES (NEW.guest_id, host, n, first_on, last_on)
    ON CONFLICT (guest_id) DO UPDATE
      SET invitation_count = EXCLUDED.invitation_count,
          last_invited_on  = EXCLUDED.last_invited_on,
          updated_at       = now();
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER guest_invitations_flag AFTER INSERT ON guest_invitations
  FOR EACH ROW EXECUTE FUNCTION guest_invitations_flag();

-- booking_guests: the guest must be on the host's list, the booking must not be confidential,
-- and there can be at most party_size − 1 named guests. Naming a guest records an invitation.
CREATE FUNCTION booking_guests_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  b bookings%ROWTYPE;
BEGIN
  SELECT * INTO b FROM bookings WHERE id = NEW.booking_id FOR UPDATE;
  IF b.member_id IS NULL THEN
    RAISE EXCEPTION 'confidential_zone' USING DETAIL = 'guests are never named on zone 6 bookings';
  END IF;
  IF (SELECT member_id FROM guests WHERE id = NEW.guest_id) IS DISTINCT FROM b.member_id THEN
    RAISE EXCEPTION 'guest_not_found';
  END IF;
  IF (SELECT count(*) FROM booking_guests WHERE booking_id = NEW.booking_id) >= b.party_size - 1 THEN
    RAISE EXCEPTION 'guests_exceed_party';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER booking_guests_guard BEFORE INSERT ON booking_guests
  FOR EACH ROW EXECUTE FUNCTION booking_guests_guard();

CREATE FUNCTION booking_guests_invite() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO guest_invitations (guest_id, invited_for, source, booking_id)
    SELECT NEW.guest_id, b.booking_date, 'booking', b.id FROM bookings b WHERE b.id = NEW.booking_id
    ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM guest_invitations WHERE booking_id = OLD.booking_id AND guest_id = OLD.guest_id;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER booking_guests_invite AFTER INSERT OR DELETE ON booking_guests
  FOR EACH ROW EXECUTE FUNCTION booking_guests_invite();

CREATE FUNCTION bookings_after_cancel() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.status = 'cancelled' AND OLD.status <> 'cancelled' THEN
    DELETE FROM guest_invitations WHERE booking_id = NEW.id;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER bookings_after_cancel AFTER UPDATE OF status ON bookings
  FOR EACH ROW EXECUTE FUNCTION bookings_after_cancel();

CREATE FUNCTION event_rsvp_guests_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  r event_rsvps%ROWTYPE;
BEGIN
  SELECT * INTO r FROM event_rsvps WHERE id = NEW.rsvp_id FOR UPDATE;
  IF (SELECT member_id FROM guests WHERE id = NEW.guest_id) IS DISTINCT FROM r.member_id THEN
    RAISE EXCEPTION 'guest_not_found';
  END IF;
  IF (SELECT count(*) FROM event_rsvp_guests WHERE rsvp_id = NEW.rsvp_id) >= r.extra_guests THEN
    RAISE EXCEPTION 'guests_exceed_party';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER event_rsvp_guests_guard BEFORE INSERT ON event_rsvp_guests
  FOR EACH ROW EXECUTE FUNCTION event_rsvp_guests_guard();

CREATE FUNCTION event_rsvp_guests_invite() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO guest_invitations (guest_id, invited_for, source, event_rsvp_id)
    SELECT NEW.guest_id, e.starts_on, 'event', r.id
      FROM event_rsvps r JOIN events e ON e.id = r.event_id
     WHERE r.id = NEW.rsvp_id
    ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM guest_invitations WHERE event_rsvp_id = OLD.rsvp_id AND guest_id = OLD.guest_id;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER event_rsvp_guests_invite AFTER INSERT OR DELETE ON event_rsvp_guests
  FOR EACH ROW EXECUTE FUNCTION event_rsvp_guests_invite();

-- =====================================================================
-- Concierge (one line, 24 hours)
-- =====================================================================

-- Topics and their options ("When"), with bilingual labels (seed.json concierge.topics).
-- default_tier is the starting tier; is_external topics are arranged outside the house, so an option marked
-- is_short_notice (less than two hours' notice) starts them at yellow.
CREATE TABLE concierge_topics (
  topic                concierge_topic PRIMARY KEY,
  position             smallint NOT NULL UNIQUE,
  in_index             boolean NOT NULL,           -- listed on the Concierge page (the first six)
  title_fa             text NOT NULL, title_en    text NOT NULL,
  subtitle_fa          text NOT NULL, subtitle_en text NOT NULL,
  -- personalised titles for the humidor locker: placeholders {locker_no} and {count}
  title_template_fa    text, title_template_en    text,
  subtitle_template_fa text, subtitle_template_en text,
  note_fa              text, note_en text,          -- extra line in the sheet (room 6, garden)
  image_key            text,
  default_tier         concierge_tier NOT NULL,
  is_external          boolean NOT NULL,
  is_active            boolean NOT NULL DEFAULT true,
  updated_at           timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE concierge_topic_options (
  topic           concierge_topic NOT NULL REFERENCES concierge_topics(topic),
  key             text NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  position        smallint NOT NULL,
  label_fa        text NOT NULL,
  label_en        text NOT NULL,
  is_short_notice boolean NOT NULL DEFAULT false,
  PRIMARY KEY (topic, key),
  UNIQUE (topic, position)
);

-- Tiers (from the operations app):
--   green  — the concierge decides alone: restaurants, hotels, gifts under concierge.green_cap_toman, car and driver,
--            tickets, courier, dry-cleaning, tailor, doctor introductions, pet care, travel, club tables and room 6,
--            cigars for the member's humidor;
--   yellow — above the cap, or less than two hours' notice → manager approval (approval_role = 'manager');
--   red    — legal matters, documents, information about other members, press, health & safety,
--            membership introductions → the owners (approval_role = 'owner').
-- Members see only status (received, in_progress, done) and the messages addressed to them.
-- Room 6: when the concierge arranges it, booking_id points at the anonymous bookings row — this column is the
-- only place where member and room 6 meet, and only concierge, manager and owner may read it.
-- The garden is never booked: an offer is recorded in garden_offered_on / garden_offered_at.
CREATE TABLE concierge_requests (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_no             integer GENERATED ALWAYS AS IDENTITY UNIQUE,   -- short number for the phone
  member_id              uuid NOT NULL REFERENCES members(id),
  topic                  concierge_topic NOT NULL REFERENCES concierge_topics(topic),
  option_key             text,
  body                   text CHECK (length(body) <= 2000),
  channel                request_channel NOT NULL DEFAULT 'app',
  needed_by              timestamptz,
  tier                   concierge_tier NOT NULL,
  tier_reason            text,
  estimated_amount_toman toman,
  status                 concierge_status NOT NULL DEFAULT 'received',
  assigned_staff_id      uuid REFERENCES staff(id),
  approval               approval_status NOT NULL DEFAULT 'not_required',
  approval_role          staff_role,
  approval_by            uuid REFERENCES staff(id),
  approval_decided_at    timestamptz,
  approval_note          text,
  booking_id             uuid REFERENCES bookings(id),
  garden_offered_on      date,
  garden_offered_at      time(0),
  created_by_staff_id    uuid REFERENCES staff(id),
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  done_at                timestamptz,
  FOREIGN KEY (topic, option_key) REFERENCES concierge_topic_options(topic, key),
  CHECK ((tier = 'green'  AND approval_role IS NULL      AND approval =  'not_required')
      OR (tier = 'yellow' AND approval_role = 'manager'  AND approval <> 'not_required')
      OR (tier = 'red'    AND approval_role = 'owner'    AND approval <> 'not_required')),
  CHECK ((approval IN ('approved', 'declined')) = (approval_decided_at IS NOT NULL AND approval_by IS NOT NULL)),
  CHECK (status <> 'done' OR approval <> 'pending'),
  CHECK ((status = 'done') = (done_at IS NOT NULL)),
  CHECK ((garden_offered_on IS NULL AND garden_offered_at IS NULL) OR topic = 'japanese_garden'),
  CHECK ((channel = 'app') = (created_by_staff_id IS NULL)),
  CHECK (body IS NOT NULL OR option_key IS NOT NULL)
);
CREATE INDEX concierge_requests_queue  ON concierge_requests (status, tier, created_at);
CREATE INDEX concierge_requests_member ON concierge_requests (member_id, created_at DESC);
CREATE INDEX concierge_requests_open_by_staff ON concierge_requests (assigned_staff_id) WHERE status <> 'done';

-- Threaded messages. Immutable once written (only read_by_member_at may be set).
-- staff_only messages are internal notes: nothing about a member is ever written outside the system.
CREATE TABLE concierge_messages (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id        uuid NOT NULL REFERENCES concierge_requests(id),
  author            message_author NOT NULL,
  staff_id          uuid REFERENCES staff(id),
  visibility        message_visibility NOT NULL DEFAULT 'member',
  body              text NOT NULL CHECK (length(btrim(body)) BETWEEN 1 AND 4000),
  auto_reply_key    text CHECK (auto_reply_key IN ('night')),
  read_by_member_at timestamptz,
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK ((author = 'staff') = (staff_id IS NOT NULL)),
  CHECK (visibility = 'member' OR author = 'staff'),
  CHECK ((author = 'system') = (auto_reply_key IS NOT NULL))
);
CREATE INDEX concierge_messages_thread ON concierge_messages (request_id, created_at);

CREATE FUNCTION concierge_messages_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' OR (NEW.id, NEW.request_id, NEW.author, NEW.staff_id, NEW.visibility, NEW.body,
                           NEW.auto_reply_key, NEW.created_at)
                    IS DISTINCT FROM (OLD.id, OLD.request_id, OLD.author, OLD.staff_id, OLD.visibility, OLD.body,
                                      OLD.auto_reply_key, OLD.created_at) THEN
    RAISE EXCEPTION 'append_only' USING DETAIL = 'concierge messages cannot be edited or deleted';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER concierge_messages_immutable BEFORE UPDATE OR DELETE ON concierge_messages
  FOR EACH ROW EXECUTE FUNCTION concierge_messages_immutable();

-- Night auto-reply: between 02:00 and 09:00 Asia/Tehran (concierge.night_window) a member's request or message
-- is answered once per night with content block concierge.night_reply:
-- «پیام شما دریافت شد. همکاران ما از ساعت نُه صبح پیگیری می‌کنند و خبر می‌دهند.»
CREATE FUNCTION concierge_night_reply(p_request uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  t      time := tehran_now()::time;
  w_from time := COALESCE((SELECT (value ->> 'from')::time FROM club_settings WHERE key = 'concierge.night_window'), '02:00');
  w_to   time := COALESCE((SELECT (value ->> 'to')::time   FROM club_settings WHERE key = 'concierge.night_window'), '09:00');
  l      lang;
  msg    text;
BEGIN
  IF NOT (t >= w_from AND t < w_to) THEN
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM concierge_messages
              WHERE request_id = p_request AND auto_reply_key = 'night'
                AND created_at > now() - INTERVAL '8 hours') THEN
    RETURN;
  END IF;
  SELECT m.language INTO l FROM concierge_requests r JOIN members m ON m.id = r.member_id WHERE r.id = p_request;
  SELECT CASE WHEN l = 'en' THEN value_en ELSE value_fa END INTO msg
    FROM content_blocks WHERE key = 'concierge.night_reply';
  msg := COALESCE(msg, CASE WHEN l = 'en'
    THEN 'Your message has been received. Our team follows up from nine in the morning and will let you know.'
    ELSE 'پیام شما دریافت شد. همکاران ما از ساعت نُه صبح پیگیری می‌کنند و خبر می‌دهند.' END);
  INSERT INTO concierge_messages (request_id, author, body, auto_reply_key) VALUES (p_request, 'system', msg, 'night');
END $$;

CREATE FUNCTION concierge_requests_after_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.channel = 'app' THEN
    PERFORM concierge_night_reply(NEW.id);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER concierge_requests_after_insert AFTER INSERT ON concierge_requests
  FOR EACH ROW EXECUTE FUNCTION concierge_requests_after_insert();

CREATE FUNCTION concierge_messages_after_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.author = 'member' THEN
    PERFORM concierge_night_reply(NEW.request_id);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER concierge_messages_after_insert AFTER INSERT ON concierge_messages
  FOR EACH ROW EXECUTE FUNCTION concierge_messages_after_insert();

-- The member's humidor locker (topic humidor_locker): kept at about 70 % humidity and 18 °C; the keeper holds the key.
CREATE TABLE humidor_lockers (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id     uuid NOT NULL UNIQUE REFERENCES members(id),
  locker_no     smallint NOT NULL UNIQUE CHECK (locker_no > 0),
  humidity_pct  numeric(4,1) NOT NULL DEFAULT 70.0 CHECK (humidity_pct BETWEEN 60 AND 80),
  temperature_c numeric(4,1) NOT NULL DEFAULT 18.0 CHECK (temperature_c BETWEEN 14 AND 24),
  updated_by    uuid REFERENCES staff(id),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE humidor_items (
  locker_id  uuid NOT NULL REFERENCES humidor_lockers(id) ON DELETE CASCADE,
  cigar_name text NOT NULL CHECK (length(btrim(cigar_name)) BETWEEN 2 AND 80),
  quantity   smallint NOT NULL CHECK (quantity >= 0),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (locker_id, cigar_name)
);

-- =====================================================================
-- Money: top-ups, gateway payments and the ledger
-- =====================================================================

-- A top-up a member asked for (or staff recorded on their behalf).
--   card          : awaiting_payment → confirmed | failed | cancelled   (Shaparak gateway; confirmed only after verify)
--   bank_transfer : pending → confirmed | rejected | cancelled          (finance staff confirm)
--   desk          : pending → confirmed | rejected | cancelled          (paid at reception; finance staff confirm)
-- Shown to the member as "Pending" until confirmed. Confirmation writes exactly one ledger 'top_up' entry.
CREATE TABLE top_up_requests (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id             uuid NOT NULL REFERENCES members(id),
  amount                toman NOT NULL CHECK (amount > 0),
  method                payment_method NOT NULL,
  status                top_up_status NOT NULL,
  bank_reference        text,                               -- transfer tracking number, entered by finance
  requested_by_staff_id uuid REFERENCES staff(id),          -- NULL when the member asked in the app
  decided_by            uuid REFERENCES staff(id),
  decided_at            timestamptz,
  reject_reason         text,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CHECK (method <> 'card' OR status IN ('awaiting_payment', 'confirmed', 'failed', 'cancelled')),
  CHECK (method =  'card' OR status IN ('pending', 'confirmed', 'rejected', 'cancelled')),
  CHECK (status <> 'rejected' OR reject_reason IS NOT NULL)
);
CREATE INDEX top_up_requests_open ON top_up_requests (created_at) WHERE status IN ('pending', 'awaiting_payment');
CREATE INDEX top_up_requests_member ON top_up_requests (member_id, created_at DESC);

-- One attempt at an Iranian Shaparak gateway (Zarinpal, SEP/Saman, Behpardakht/Mellat …).
-- Gateways work in Rial: amount_rial = top_up_requests.amount × 10. The ledger entry is written only after the
-- server-to-server verify call succeeds, never on the browser redirect alone.
CREATE TABLE payments (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  top_up_request_id uuid NOT NULL REFERENCES top_up_requests(id),
  gateway           text NOT NULL CHECK (gateway ~ '^[a-z][a-z0-9_]*$'),
  amount_rial       bigint NOT NULL CHECK (amount_rial > 0 AND amount_rial % 10 = 0),
  authority         text,                       -- the gateway's token for this payment
  status            payment_status NOT NULL DEFAULT 'initiated',
  ref_id            text,                       -- bank reference number after verify
  card_pan_masked   text CHECK (card_pan_masked ~ '^[0-9]{6}\*{6}[0-9]{4}$'),
  failure_code      text,
  verify_payload    jsonb,                      -- gateway verify response (no full card numbers)
  created_at        timestamptz NOT NULL DEFAULT now(),
  redirected_at     timestamptz,
  verified_at       timestamptz,
  failed_at         timestamptz,
  UNIQUE (gateway, authority),
  CHECK ((status = 'verified') = (verified_at IS NOT NULL AND ref_id IS NOT NULL))
);
CREATE INDEX payments_top_up ON payments (top_up_request_id);

-- Balance effect of a ledger row: top_up adds, spend and refund subtract; joining_fee and carry_over never move the
-- prepaid charge. A reversal (reverses_id set) has the opposite effect of the row it reverses.
CREATE FUNCTION ledger_effect(k ledger_kind, amount bigint, is_reversal boolean) RETURNS bigint
LANGUAGE sql IMMUTABLE AS $$
  SELECT (CASE k WHEN 'top_up' THEN amount WHEN 'spend' THEN -amount WHEN 'refund' THEN -amount ELSE 0 END)
       * (CASE WHEN is_reversal THEN -1 ELSE 1 END)
$$;

CREATE SEQUENCE receipt_no_seq START 40001;

-- THE LEDGER. Append-only: rows are never updated or deleted (trigger + REVOKE below); a mistake is corrected by
-- a reversal row (reverses_id) dated today. The balance is never stored — it is derived (view member_wallet).
--   joining_fee : one-off, non-refundable. Recorded for the statement; it is NOT part of the prepaid charge.
--   top_up      : card (after gateway verify), bank transfer or desk (after finance confirms).
--   spend       : every visit, recorded per zone, with the number of guests. Guests never pay: their share is in
--                 the host's amount. There is no discount field, because there are no discounts, ever.
--   carry_over  : a marker written by the year-end job: the balance carried into the new club year (balance effect 0).
--                 Unused charge is never forfeited and there is no annual minimum spend.
--   refund      : returns prepaid charge (e.g. on expulsion). Because the joining fee never enters the balance,
--                 it can never be refunded.
-- There is no debt and no credit line: an entry that would take the balance below zero is rejected
-- ('insufficient_charge' / 'refund_exceeds_balance'). A visit the charge does not cover is settled at the desk first
-- (a top_up), then spent. Near or below the floor the member sees only a quiet private note.
CREATE TABLE ledger_entries (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id         uuid NOT NULL REFERENCES members(id),
  kind              ledger_kind NOT NULL,
  amount            toman NOT NULL,
  balance_effect    bigint GENERATED ALWAYS AS (ledger_effect(kind, amount, reverses_id IS NOT NULL)) STORED,
  effective_on      date NOT NULL DEFAULT tehran_today(),   -- the visit / payment date (Asia/Tehran)
  club_year         smallint NOT NULL REFERENCES club_years(year),
  zone_id           smallint REFERENCES zones(id),          -- spend only: where the money was spent
  guest_count       smallint CHECK (guest_count BETWEEN 0 AND 7),   -- spend only: guests with the member
  booking_id        uuid REFERENCES bookings(id),           -- spend only, never a confidential booking
  method            payment_method,                         -- top_up / joining_fee / refund
  top_up_request_id uuid UNIQUE REFERENCES top_up_requests(id),
  receipt_no        text NOT NULL UNIQUE DEFAULT ('R-' || nextval('receipt_no_seq')),
  reverses_id       uuid UNIQUE REFERENCES ledger_entries(id),
  reason            text,
  approved_by       uuid REFERENCES staff(id),              -- refunds: the owner who approved
  created_by        uuid REFERENCES staff(id),              -- NULL = system (gateway verify, carry-over job)
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (amount > 0 OR kind = 'carry_over'),
  CHECK ((kind = 'spend') = (zone_id IS NOT NULL)),
  CHECK ((kind = 'spend') = (guest_count IS NOT NULL)),
  CHECK (kind = 'spend' OR booking_id IS NULL),
  CHECK ((kind IN ('top_up', 'joining_fee', 'refund')) = (method IS NOT NULL)),
  CHECK (kind = 'top_up' OR top_up_request_id IS NULL),
  CHECK (reverses_id IS NULL OR top_up_request_id IS NULL),
  CHECK (kind <> 'carry_over' OR reverses_id IS NULL),
  CHECK (reverses_id IS NULL OR reason IS NOT NULL),
  CHECK (kind <> 'refund' OR reason IS NOT NULL)
);
CREATE INDEX ledger_entries_member_timeline ON ledger_entries (member_id, effective_on DESC, created_at DESC, id DESC);
CREATE INDEX ledger_entries_member_year     ON ledger_entries (member_id, club_year, kind);
CREATE UNIQUE INDEX ledger_entries_one_carry_over ON ledger_entries (member_id, club_year) WHERE kind = 'carry_over';

CREATE FUNCTION ledger_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  y    club_years%ROWTYPE;
  orig ledger_entries%ROWTYPE;
  bal  bigint;
  eff  bigint;
BEGIN
  NEW.club_year := COALESCE(NEW.club_year, club_year_of(NEW.effective_on));
  SELECT * INTO y FROM club_years WHERE year = NEW.club_year;
  IF y.year IS NULL THEN
    RAISE EXCEPTION 'club_year_missing' USING DETAIL = format('no club_years row for %s', NEW.effective_on);
  END IF;
  IF NEW.effective_on NOT BETWEEN y.starts_on AND y.ends_on THEN
    RAISE EXCEPTION 'club_year_mismatch';
  END IF;
  IF NEW.kind = 'carry_over' AND NEW.effective_on <> y.starts_on THEN
    RAISE EXCEPTION 'club_year_mismatch' USING DETAIL = 'a carry-over opens its club year';
  END IF;
  IF NEW.effective_on > tehran_today() THEN
    RAISE EXCEPTION 'effective_date_in_future';
  END IF;

  IF NEW.reverses_id IS NOT NULL THEN
    SELECT * INTO orig FROM ledger_entries WHERE id = NEW.reverses_id;
    IF orig.reverses_id IS NOT NULL THEN
      RAISE EXCEPTION 'entry_already_reversed' USING DETAIL = 'a reversal cannot itself be reversed';
    END IF;
    IF orig.member_id <> NEW.member_id OR orig.kind <> NEW.kind OR orig.amount <> NEW.amount THEN
      RAISE EXCEPTION 'reversal_mismatch';
    END IF;
  END IF;

  IF NEW.booking_id IS NOT NULL AND (SELECT member_id FROM bookings WHERE id = NEW.booking_id) IS DISTINCT FROM NEW.member_id THEN
    RAISE EXCEPTION 'confidential_zone' USING DETAIL = 'a spend may link only to the member''s own, non-confidential booking';
  END IF;

  -- one writer per member at a time; then forbid a negative balance (no debt, no credit line)
  PERFORM pg_advisory_xact_lock(hashtextextended('ledger:' || NEW.member_id::text, 0));
  eff := ledger_effect(NEW.kind, NEW.amount, NEW.reverses_id IS NOT NULL);
  IF eff < 0 THEN
    SELECT COALESCE(SUM(balance_effect), 0) INTO bal FROM ledger_entries WHERE member_id = NEW.member_id;
    IF bal + eff < 0 THEN
      RAISE EXCEPTION '%', CASE WHEN NEW.kind = 'refund' AND NEW.reverses_id IS NULL
                                THEN 'refund_exceeds_balance' ELSE 'insufficient_charge' END
        USING DETAIL = format('balance %s, entry %s', bal, eff);
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER ledger_entries_guard BEFORE INSERT ON ledger_entries
  FOR EACH ROW EXECUTE FUNCTION ledger_guard();
CREATE TRIGGER ledger_entries_append_only BEFORE UPDATE OR DELETE ON ledger_entries
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
CREATE TRIGGER ledger_entries_no_truncate BEFORE TRUNCATE ON ledger_entries
  FOR EACH STATEMENT EXECUTE FUNCTION forbid_change();

-- THE WALLET (derived, never stored). One row per member for the current club year (Asia/Tehran today).
--   balance                = Σ balance_effect over all entries
--   carried_from_last_year = Σ balance_effect of entries dated before this club year (= the opening balance;
--                            the carry_over marker written by the job holds the same figure)
--   top_ups_this_year, spent_this_year, refunded_this_year: net of reversals
--   so balance = carried_from_last_year + top_ups_this_year − spent_this_year − refunded_this_year.
--   near_floor  = balance < floor × wallet.near_floor_ratio (1.5)   → the quiet private note
--   below_floor = balance < floor
-- club_years must contain the current year, otherwise the view is empty.
CREATE VIEW member_wallet AS
WITH cy AS (
  SELECT year, starts_on, ends_on FROM club_years WHERE tehran_today() BETWEEN starts_on AND ends_on
), agg AS (
  SELECT l.member_id,
         SUM(l.balance_effect)                                                              AS balance,
         SUM(l.balance_effect) FILTER (WHERE l.effective_on < cy.starts_on)                 AS carried,
         SUM(l.balance_effect) FILTER (WHERE l.kind = 'top_up' AND l.effective_on >= cy.starts_on) AS top_ups,
        -SUM(l.balance_effect) FILTER (WHERE l.kind = 'spend'  AND l.effective_on >= cy.starts_on) AS spent,
        -SUM(l.balance_effect) FILTER (WHERE l.kind = 'refund' AND l.effective_on >= cy.starts_on) AS refunded,
         SUM(CASE WHEN l.reverses_id IS NULL THEN l.amount ELSE -l.amount END)
             FILTER (WHERE l.kind = 'joining_fee')                                          AS joining_fee,
         MIN(l.effective_on) FILTER (WHERE l.kind = 'joining_fee' AND l.reverses_id IS NULL) AS joining_fee_paid_on
    FROM ledger_entries l CROSS JOIN cy
   GROUP BY l.member_id
)
SELECT m.id                                   AS member_id,
       cy.year                                AS club_year,
       cy.starts_on                           AS club_year_starts_on,
       cy.ends_on                             AS club_year_ends_on,
       COALESCE(a.balance, 0)::bigint         AS balance,
       m.charge_floor_toman::bigint           AS floor,
       COALESCE(a.carried, 0)::bigint         AS carried_from_last_year,
       COALESCE(a.top_ups, 0)::bigint         AS top_ups_this_year,
       COALESCE(a.spent, 0)::bigint           AS spent_this_year,
       COALESCE(a.refunded, 0)::bigint        AS refunded_this_year,
       COALESCE(a.joining_fee, 0)::bigint     AS joining_fee_paid,
       a.joining_fee_paid_on,
       (SELECT COALESCE(SUM(t.amount), 0) FROM top_up_requests t
         WHERE t.member_id = m.id AND t.status IN ('pending', 'awaiting_payment'))::bigint AS pending_top_ups,
       COALESCE(a.balance, 0) < m.charge_floor_toman * setting_numeric('wallet.near_floor_ratio', 1.5) AS near_floor,
       COALESCE(a.balance, 0) < m.charge_floor_toman                                                AS below_floor
  FROM members m
 CROSS JOIN cy
  LEFT JOIN agg a ON a.member_id = m.id;

-- "Spend by room" on the wallet page: this club year, per zone, net of reversals.
CREATE VIEW member_spend_by_zone AS
SELECT l.member_id,
       cy.year                                    AS club_year,
       l.zone_id,
       (-SUM(l.balance_effect))::bigint           AS spent,
       COUNT(*) FILTER (WHERE l.reverses_id IS NULL) AS visits
  FROM ledger_entries l
  JOIN club_years cy ON tehran_today() BETWEEN cy.starts_on AND cy.ends_on
 WHERE l.kind = 'spend' AND l.effective_on >= cy.starts_on
 GROUP BY l.member_id, cy.year, l.zone_id;

-- Year-end carry-over job (POST /v1/admin/ledger/carry-over). Writes, for every member with ledger history, a
-- carry_over marker into the next year equal to the balance at the end of p_year, and marks p_year closed.
-- Idempotent: one carry_over per member and year (unique index). Nothing is ever subtracted at year end.
CREATE FUNCTION close_club_year(p_year smallint, p_staff uuid) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  y   club_years%ROWTYPE;
  nxt club_years%ROWTYPE;
  n   integer;
BEGIN
  SELECT * INTO y   FROM club_years WHERE year = p_year FOR UPDATE;
  SELECT * INTO nxt FROM club_years WHERE year = p_year + 1;
  IF y.year IS NULL OR nxt.year IS NULL THEN
    RAISE EXCEPTION 'club_year_missing';
  END IF;
  IF tehran_today() < nxt.starts_on THEN
    RAISE EXCEPTION 'club_year_not_over';
  END IF;
  INSERT INTO ledger_entries (member_id, kind, amount, effective_on, club_year, reason, created_by)
  SELECT l.member_id, 'carry_over', SUM(l.balance_effect)::bigint, nxt.starts_on, nxt.year,
         format('Balance carried from %s', p_year), p_staff
    FROM ledger_entries l
   WHERE l.effective_on <= y.ends_on
   GROUP BY l.member_id
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE club_years SET closed_at = COALESCE(closed_at, now()), closed_by = COALESCE(closed_by, p_staff) WHERE year = p_year;
  RETURN n;
END $$;

-- "Report a problem" on a transaction → the finance desk's queue.
CREATE TABLE transaction_reports (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id         uuid NOT NULL REFERENCES members(id),
  ledger_entry_id   uuid NOT NULL REFERENCES ledger_entries(id),
  message           text CHECK (length(message) <= 1000),
  status            report_status NOT NULL DEFAULT 'open',
  resolved_by       uuid REFERENCES staff(id),
  resolved_at       timestamptz,
  resolution_note   text,
  reversal_entry_id uuid REFERENCES ledger_entries(id),
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK ((status = 'resolved') = (resolved_at IS NOT NULL AND resolved_by IS NOT NULL))
);
CREATE INDEX transaction_reports_open ON transaction_reports (created_at) WHERE status = 'open';

-- "Statement": a PDF sent privately by email (built by a worker from the ledger).
CREATE TABLE statement_requests (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id   uuid NOT NULL REFERENCES members(id),
  period_from date NOT NULL,
  period_to   date NOT NULL,
  delivery    text NOT NULL DEFAULT 'email' CHECK (delivery = 'email'),
  state       delivery_status NOT NULL DEFAULT 'queued',
  sent_at     timestamptz,
  last_error  text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CHECK (period_to >= period_from)
);

-- Background jobs started from the staff API (carry-over, bulk statements).
CREATE TABLE jobs (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind        job_kind NOT NULL,
  status      job_status NOT NULL DEFAULT 'queued',
  params      jsonb NOT NULL DEFAULT '{}',
  result      jsonb,
  error       text,
  created_by  uuid REFERENCES staff(id),
  created_at  timestamptz NOT NULL DEFAULT now(),
  started_at  timestamptz,
  finished_at timestamptz
);

-- Expulsion (POST /v1/admin/members/{id}/expel): the remaining charge is refunded, the joining fee is not;
-- future bookings and RSVPs are cancelled; every session is revoked (trigger members_after_status).
-- Returns the refund entry id (NULL when the balance was zero).
CREATE FUNCTION expel_member(p_member uuid, p_staff uuid, p_approved_by uuid, p_reason text,
                             p_refund_method payment_method) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  bal    bigint;
  refund uuid;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('ledger:' || p_member::text, 0));
  SELECT COALESCE(SUM(balance_effect), 0) INTO bal FROM ledger_entries WHERE member_id = p_member;
  IF bal > 0 THEN
    INSERT INTO ledger_entries (member_id, kind, amount, method, reason, approved_by, created_by)
    VALUES (p_member, 'refund', bal, p_refund_method, p_reason, p_approved_by, p_staff)
    RETURNING id INTO refund;
  END IF;
  UPDATE bookings SET status = 'cancelled', cancelled_at = now(), cancelled_by = 'staff', cancel_reason = 'membership ended'
   WHERE member_id = p_member AND status = 'held' AND booking_date >= tehran_today();
  UPDATE event_rsvps r SET status = 'cancelled', cancelled_by = 'staff'
    FROM events e
   WHERE r.event_id = e.id AND r.member_id = p_member AND r.status <> 'cancelled' AND e.starts_on >= tehran_today();
  UPDATE members SET status = 'expelled', expelled_at = now(), status_reason = p_reason, status_changed_at = now()
   WHERE id = p_member;
  RETURN refund;
END $$;

CREATE FUNCTION members_after_status() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.status <> 'active' AND NEW.status IS DISTINCT FROM OLD.status THEN
    UPDATE sessions SET revoked_at = now(), revoked_reason = 'member_status'
     WHERE member_id = NEW.id AND revoked_at IS NULL;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER members_after_status AFTER UPDATE OF status ON members
  FOR EACH ROW EXECUTE FUNCTION members_after_status();

CREATE FUNCTION staff_after_deactivate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT NEW.is_active AND OLD.is_active THEN
    UPDATE sessions SET revoked_at = now(), revoked_reason = 'staff_deactivated'
     WHERE staff_id = NEW.id AND revoked_at IS NULL;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER staff_after_deactivate AFTER UPDATE OF is_active ON staff
  FOR EACH ROW EXECUTE FUNCTION staff_after_deactivate();

-- =====================================================================
-- Idempotency and audit
-- =====================================================================

-- Idempotency-Key header on money and booking POSTs (bookings, top-ups, concierge requests, ledger entries):
-- the first response is stored and replayed for 24 h; a different body under the same key is 409 idempotency_conflict.
CREATE TABLE idempotency_keys (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scope           text NOT NULL,                          -- 'POST /v1/bookings'
  key             text NOT NULL CHECK (length(key) BETWEEN 8 AND 100),
  member_id       uuid REFERENCES members(id),
  staff_id        uuid REFERENCES staff(id),
  request_hash    bytea NOT NULL,
  response_status smallint,
  response_body   jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE NULLS NOT DISTINCT (scope, key, member_id, staff_id)
);
CREATE INDEX idempotency_keys_created ON idempotency_keys (created_at);

-- AUDIT LOG. Written by the API for every staff read or write of member data (and for sign-ins), one row per
-- request and subject. fields lists the names of the fields read or changed — never their values.
-- Append-only. Partition by month (PARTITION BY RANGE (at)) once it grows; keep for as long as the owners decide.
CREATE TABLE audit_log (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at                timestamptz NOT NULL DEFAULT now(),
  actor             audit_actor NOT NULL,
  staff_id          uuid REFERENCES staff(id),
  member_id         uuid REFERENCES members(id),       -- the member acting, when actor = 'member'
  action            audit_action NOT NULL,
  entity            text NOT NULL,                     -- 'member', 'ledger_entry', 'concierge_request', 'booking' …
  entity_id         text,
  subject_member_id uuid REFERENCES members(id),       -- whose data was touched
  fields            text[],
  reason            text,                              -- e.g. 'in-person identity check'
  request_id        uuid,
  ip                inet,
  user_agent        text,
  CHECK ((actor = 'staff') = (staff_id IS NOT NULL)),
  CHECK ((actor = 'member') = (member_id IS NOT NULL))
);
CREATE INDEX audit_log_subject ON audit_log (subject_member_id, at DESC);
CREATE INDEX audit_log_staff   ON audit_log (staff_id, at DESC);
CREATE INDEX audit_log_at      ON audit_log (at DESC);
CREATE TRIGGER audit_log_append_only BEFORE UPDATE OR DELETE ON audit_log
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
CREATE TRIGGER audit_log_no_truncate BEFORE TRUNCATE ON audit_log
  FOR EACH STATEMENT EXECUTE FUNCTION forbid_change();

-- =====================================================================
-- updated_at maintenance
-- =====================================================================
DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['staff', 'club_settings', 'content_blocks', 'zones', 'applications', 'members',
                           'notification_prefs', 'guests', 'home_features', 'home_stories', 'house_rules',
                           'bookings', 'events', 'event_rsvps', 'potential_members', 'concierge_topics',
                           'concierge_requests', 'humidor_lockers', 'humidor_items', 'top_up_requests'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON %I FOR EACH ROW EXECUTE FUNCTION touch_updated_at()',
                   t || '_touch_updated_at', t);
  END LOOP;
END $$;

-- =====================================================================
-- Database roles (adapt names to the deployment)
-- =====================================================================
-- The API connects as a role that cannot rewrite history, even if the triggers were dropped:
--   CREATE ROLE vault_api LOGIN;
--   GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO vault_api;
--   GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO vault_api;
--   REVOKE UPDATE, DELETE, TRUNCATE ON ledger_entries, audit_log FROM vault_api;
-- Backups: daily, encrypted, kept on hardware the club controls (never a public cloud).
