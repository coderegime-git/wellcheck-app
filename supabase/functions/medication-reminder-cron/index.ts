import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const EXCLUDED_FAMILY_IDS = new Set<string>([
  //"e99c47ce-346e-47f3-bb81-4f33309dac8a",
]);

// Roles that act as supervisors / monitors (receive notification ONLY ONCE per missed dose)
const LEADER_MONITOR_ROLES = new Set([
  "leader",
  "monitor",
  "admin",
  "owner",
  "parent",
]);

// Roles that represent care recipients / patients (receive repeat alerts UNTIL logged as taken)
const CARE_RECIPIENT_ROLES = new Set([
  "senior",
  "student",
  "child",
]);

// Cutoff timestamp to repair historical dose_logs where last_nagged_at was erroneously
// set during failed runs before this fix was deployed.
const HISTORICAL_FIX_CUTOFF = "2026-10-30T07:30:00.000Z";

// Repeat gap: Slightly under 1 min (50 seconds) so cron jitter doesn't skip a cycle.
const REPEAT_GAP_MS = 50 * 1000;

// Reminder cadence chosen by the family leader per medication
// (`medications.reminder_mode`):
//   continuous   - repeat as soon as the cron cadence allows (50 s), as before
//   intermittent - repeat at most once every 30 minutes, for people who are out
//                  and do not need a reminder every few minutes
const INTERMITTENT_REPEAT_GAP_MS = 30 * 60 * 1000;

/** Minimum gap between two repeat alerts for one medication. */
function repeatGapMs(med: any): number {
  const mode = String(med?.reminder_mode ?? "").toLowerCase().trim();
  return mode === "intermittent"
    ? INTERMITTENT_REPEAT_GAP_MS
    : REPEAT_GAP_MS;
}

// Pre-dose reminders, mirroring the local scheduler in
// lib_phone/services/dose_notification_service.dart (`_countdownMinutes` = 15,
// `_repeatInterval` = 5): a reminder at 15, 10 and 5 minutes before the dose.
// These pushes are only sent when the medication is NOT synced to the device
// (`is_synced` false), because a synced device already schedules them locally.
const PRE_DOSE_REMINDER_MINUTES = [15, 10, 5];
// A reminder mark counts as "due" for the 60 s right after it is crossed, so a
// slightly late cron tick still sends it exactly once.
const PRE_DOSE_MARK_WINDOW_MS = 60 * 1000;
// Never send two pre-dose pushes for the same dose within this gap (guards
// against overlapping/duplicate cron runs in the same minute).
const PRE_DOSE_DEDUPE_MS = 3 * 60 * 1000;

// How far back an unresolved missed dose keeps nagging. After 24 hours a missed
// dose is no longer actionable, so nagging stops at that point.
const MISSED_NAG_LOOKBACK_MS = 24 * 60 * 60 * 1000;
// Max repeat alerts per cron run (protects the rate limit)
const MAX_REPEATS_PER_RUN = 155;

// Local notifications on Android and iOS expire after ~30 minutes (maximum ~26 notifications).
// After 30 minutes from scheduled_at, if the dose is still missed, failover to cloud push.
const LOCAL_NOTIFICATION_EXPIRY_MS = 30 * 60 * 1000;

// Grace period after a dose's scheduled_at before it is marked missed.
const GRACE_PERIOD_MS = 5 * 60 * 1000;

// A dose is considered "handled" when a taken / not_taken / skipped log exists for
// the same slot. This is the MAXIMUM window; it is clamped to half the gap between
// two consecutive schedule_times so it can never reach a neighbouring dose (see
// slotMatchMs). Times can be minutes apart (10:36, 10:40, 10:43), and a window that
// wide made the 10:36 log look like it covered the 10:40 slot, so no missed row was
// ever written for the later doses.
const SLOT_MATCH_MS = 15 * 60 * 1000;

// How many consecutive overdue slots one medication can be caught up on per run.
const MAX_SLOTS_PER_MED_PER_RUN = 10;

// Overdue slots older than this are advanced silently (no missed row, no push) so a
// dose missed more than 24 hours ago is never logged as missed.
const STALE_SLOT_MS = 24 * 60 * 60 * 1000;

// Timezone used for schedule_times wall-clock math and for alert formatting when
// the medication row does not carry its own timezone.
const DEFAULT_TIMEZONE = "America/New_York";
const MAX_DAYS_AHEAD = 400;

type Supabase = ReturnType<typeof createClient>;
type PushResult = { ok: boolean; rateLimited: boolean };
type Time = { hour: number; minute: number };
type DateParts = { year: number; month: number; day: number };


// ---------- helpers ----------

// Display name of the assigned user, used in leader/monitor alerts
async function getUserName(
  supabase: Supabase,
  userId: string | null,
): Promise<string> {
  if (!userId) return "Someone";

  const { data, error } = await supabase
    .from("profiles")
    .select("full_name")
    .eq("id", userId)
    .maybeSingle();

  if (error) console.error("Failed to fetch user name:", error);
  return data?.full_name ?? "Someone";
}

interface FamilyRecipients {
  familyId: string | null;
  leaders: string[];
  careRecipients: string[];
}

/**
 * Resolves family members separated strictly by role:
 * - leaders: leader, monitor, admin, parent, owner, and family created_by (alerted ONCE)
 * - careRecipients: senior, student, child, or non-leader assigned user (alerted UNTIL logged)
 *
 * Guaranteed: leaders and careRecipients are mutually exclusive.
 */
async function resolveFamilyRecipients(
  supabase: Supabase,
  familyId: string | null,
  assignedTo: string | null,
): Promise<FamilyRecipients> {
  let resolvedFamilyId = familyId;

  // If familyId is missing, resolve it from family_members using assignedTo
  if (!resolvedFamilyId && assignedTo) {
    const { data: memberRec, error: memErr } = await supabase
      .from("family_members")
      .select("family_id")
      .eq("user_id", assignedTo)
      .limit(1)
      .maybeSingle();

    if (!memErr && memberRec?.family_id) {
      resolvedFamilyId = memberRec.family_id;
    }
  }

  const leaderIds = new Set<string>();
  const careRecipientIds = new Set<string>();

  if (resolvedFamilyId) {
    const [membersRes, familyRes] = await Promise.all([
      supabase
        .from("family_members")
        .select("user_id, role")
        .eq("family_id", resolvedFamilyId),
      supabase
        .from("families")
        .select("created_by")
        .eq("id", resolvedFamilyId)
        .maybeSingle(),
    ]);

    if (membersRes.error) {
      console.error("Failed to fetch family members:", membersRes.error);
    } else {
      for (const m of membersRes.data ?? []) {
        if (!m.user_id) continue;
        const role = (m.role ?? "").toLowerCase().trim();
        if (LEADER_MONITOR_ROLES.has(role)) {
          leaderIds.add(m.user_id);
        } else if (CARE_RECIPIENT_ROLES.has(role)) {
          careRecipientIds.add(m.user_id);
        }
      }
    }

    if (familyRes.data?.created_by) {
      leaderIds.add(familyRes.data.created_by);
    }
  }

  // If assignedTo is provided and is NOT a leader, treat as care recipient
  if (assignedTo && !leaderIds.has(assignedTo)) {
    careRecipientIds.add(assignedTo);
  }

  // Leaders/monitors must NEVER be in careRecipientIds
  for (const leaderId of leaderIds) {
    careRecipientIds.delete(leaderId);
  }

  return {
    familyId: resolvedFamilyId,
    leaders: [...leaderIds],
    careRecipients: [...careRecipientIds],
  };
}

/**
 * Sends push notification to a list of users via push-router.
 * If any individual user has no active FCM token (status 404),
 * it logs and continues gracefully WITHOUT failing other users or the workflow.
 */
async function sendPushToUsers(
  supabase: Supabase,
  userIds: string[],
  title: string,
  body: string,
  action: string,
  medicationId: string | null = null,
  ignoreSyncStatus = false,
): Promise<PushResult> {
  let anySent = false;
  let rateLimited = false;
  let serverError = false;

  const uniqueUserIds = [...new Set(userIds.filter(Boolean))];
  if (uniqueUserIds.length === 0) {
    return { ok: true, rateLimited: false };
  }

  // Filter users by is_synced status unless explicitly ignored (e.g., for leaders)
  // Note: In current cron usage, sendPushToUsers is called per medication.
  // Batching across different medications would require refactoring the main loop.
  // For the current a-per-medication call pattern, we fetch sync status once per medication.
  const targets = uniqueUserIds;
  if (!ignoreSyncStatus && medicationId) {
    const { data: med, error: medErr } = await supabase
      .from("medications")
      .select("is_synced")
      .eq("id", medicationId)
      .maybeSingle();

    if (medErr) {
      console.error(
        `[sendPushToUsers] Error fetching sync status for med ${medicationId}:`,
        medErr,
      );
    } else if (med && med.is_synced === true) {
      console.log(
        `[LOCAL_SYNC_ACTIVE] Skipping push for medication ${medicationId} (is_synced=true)`,
      );
      return { ok: true, rateLimited: false };
    }
  }

  const results = await Promise.all(targets.map(async (userId) => {
    try {
      const { data, error } = await supabase.functions.invoke(
        "push-router",
        {
          body: {
            target_user_id: userId,
            title,
            body,
            action,
          },
        },
      );

      if (error) {
        const context = (error as any).context;
        const status = context?.status;
        let responseBody: any = null;

        if (context && typeof context.json === "function") {
          try {
            responseBody = await context.json();
          } catch {
            responseBody = null;
          }
        }

        if (
          (error as any)?.context?.name === "RateLimitError" ||
          status === 429
        ) {
          console.warn(`[sendPushToUsers] Rate limited on user ${userId}`);
          return { rateLimited: true };
        }

        const isMissingFcm = status === 404 ||
          (responseBody &&
            typeof responseBody === "object" &&
            (String(responseBody.error ?? "").includes("No active FCM token") ||
              String(responseBody.error ?? "").includes("token")));

        if (isMissingFcm) {
          console.warn(
            `[sendPushToUsers] User ${userId} has no active FCM token. Skipping.`,
          );
          return { ok: false, missingFcm: true };
        }

        console.error("Push router invocation failed", {
          userId,
          action,
          errorName: (error as any).name,
          errorMessage: error.message,
          status,
          responseBody,
        });
        return { ok: false, serverError: status && status >= 500 };
      } else if (data?.success === true) {
        console.log("Push router accepted request", {
          userId,
          action,
          response: data,
        });
        return { ok: true };
      } else {
        console.warn("Push router did not confirm delivery", {
          userId,
          action,
          response: data,
        });
        return { ok: false };
      }
    } catch (error) {
      console.error("Unexpected push invocation error", {
        userId,
        action,
        error: String(error),
      });
      return { ok: false, serverError: true };
    }
  }));

  for (const res of results) {
    if (res.ok) anySent = true;
    if (res.rateLimited) rateLimited = true;
    if (res.serverError) serverError = true;
  }

  return {
    ok: anySent || (!serverError && !rateLimited),
    rateLimited,
  };
}

/**
 * Sends EXACTLY ONE consolidated push notification to leaders and monitors
 * summarizing the missed medication(s) for a given care recipient.
 */
async function sendLeaderMissedAlert(
  supabase: Supabase,
  familyId: string | null,
  subUserId: string | null,
  medNames: string[],
): Promise<PushResult> {
  const recipients = await resolveFamilyRecipients(
    supabase,
    familyId,
    subUserId,
  );
  const leaderTargets = recipients.leaders.filter((id) => id !== subUserId);

  if (leaderTargets.length === 0) {
    console.log(
      `[LeaderAlert] No leaders/monitors to notify for family ${familyId}`,
    );
    return { ok: true, rateLimited: false };
  }

  const name = await getUserName(supabase, subUserId);
  const uniqueMedNames = [...new Set(medNames.filter(Boolean))];
  const medSummary = uniqueMedNames.length === 1
    ? uniqueMedNames[0]
    : `${uniqueMedNames.length} scheduled medications (${
      uniqueMedNames.slice(0, 3).join(", ")
    }${uniqueMedNames.length > 3 ? "..." : ""})`;

  const body = `${name} has not marked ${medSummary} as taken`;
  console.log(
    `[LeaderAlert] Sending 1-time push to leaders/monitors (${leaderTargets.length} targets: ${
      leaderTargets.join(", ")
    }): "${body}"`,
  );

  return await sendPushToUsers(
    supabase,
    leaderTargets,
    "⚠️ Missed Medication",
    body,
    "medication_missed",
    null, // Leaders don't follow a single medication sync status
    true, // Bypass sync filter for leaders/monitors
  );
}

// Stage 1: "time to take it" -> assigned care recipient (senior/student)
async function notifyMedicationReminder(
  supabase: Supabase,
  med: any,
): Promise<PushResult> {
  if (!med.assigned_to) return { ok: true, rateLimited: false };

  if (EXCLUDED_FAMILY_IDS.has(med.family_id)) {
    console.log("Skipping reminder for excluded family:", med.family_id);
    return { ok: true, rateLimited: false };
  }

  return await sendPushToUsers(
    supabase,
    [med.assigned_to],
    "💊 Medication Reminder",
    `Time to take ${med.medication_name}`,
    "medication_reminder",
    med.id, // Pass medicationId for sync filtering
    false, // Care recipient: apply sync filter
  );
}

// ---------- schedule helpers ----------
//
// `medications.scheduled_at` is a single pointer to the NEXT pending dose slot.
// `schedule_times` holds the wall-clock times ("09:00", "13:00", "20:00") in the
// family's timezone; every entry is its own dose. After a dose is taken, skipped
// or missed the pointer moves to the next entry on the same day, and only when
// that day is exhausted does the recurrence rule advance the day.

const _formatterCache = new Map<string, Intl.DateTimeFormat>();

function formatterFor(timeZone: string): Intl.DateTimeFormat {
  let fmt = _formatterCache.get(timeZone);
  if (!fmt) {
    fmt = new Intl.DateTimeFormat("en-US", {
      timeZone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false,
    });
    _formatterCache.set(timeZone, fmt);
  }
  return fmt;
}

/**
 * How slot math reads wall-clock times for one medication.
 *
 * `tz` is an IANA zone (DST aware). When the row carries no usable timezone the
 * offset is inferred from `scheduled_at` + `schedule_times`, so the cron follows
 * the offset the app actually stored instead of assuming a hardcoded zone. That
 * assumption used to shift slots by hours for families outside New York, leaving
 * `scheduled_at` in the future and the whole day with no reminders and no missed
 * records.
 */
type Zone = { tz: string | null; offsetMs: number };

function isValidTimeZone(tz: string): boolean {
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: tz });
    return true;
  } catch {
    return false;
  }
}

/**
 * Zone offset (ms, local minus UTC, e.g. +5h for UTC+5) implied by reading
 * `scheduled_at` as one of the schedule_times.
 */
function inferOffsetMs(med: any): number | null {
  const slot = Date.parse(String(med?.scheduled_at ?? ""));
  const times = parseScheduleTimes(med);
  if (Number.isNaN(slot) || times.length === 0) return null;

  const candidates: number[] = [];
  for (const shift of [0, -1, 1]) {
    const day = new Date(slot + shift * 86400000);
    for (const time of times) {
      const naive = Date.UTC(
        day.getUTCFullYear(),
        day.getUTCMonth(),
        day.getUTCDate(),
        time.hour,
        time.minute,
      );
      const offset = naive - slot;
      // Real zones are multiples of 15 minutes and within +/-14 hours.
      if (offset % (15 * 60 * 1000) !== 0) continue;
      if (Math.abs(offset) > 14 * 3600000) continue;
      candidates.push(offset);
    }
  }
  if (candidates.length === 0) return null;

  // Prefer whole-hour offsets, then the smallest: this resolves the ambiguity
  // between "the pointer is the first dose" and "the pointer is a later dose".
  candidates.sort((a, b) => {
    const aWhole = a % 3600000 === 0 ? 0 : 1;
    const bWhole = b % 3600000 === 0 ? 0 : 1;
    if (aWhole !== bWhole) return aWhole - bWhole;
    return Math.abs(a) - Math.abs(b);
  });
  return candidates[0];
}

function resolveZone(med: any): Zone {
  const raw = med?.timezone ?? med?.time_zone;
  if (typeof raw === "string" && isValidTimeZone(raw.trim())) {
    return { tz: raw.trim(), offsetMs: 0 };
  }
  const inferred = inferOffsetMs(med);
  if (inferred !== null) return { tz: null, offsetMs: inferred };
  return { tz: DEFAULT_TIMEZONE, offsetMs: 0 };
}

/** Wall-clock parts of [date] in [zone]. */
function partsIn(
  zone: Zone,
  date: Date,
): DateParts & Time & { second: number } {
  if (zone.tz) return zonedParts(date, zone.tz);
  const shifted = new Date(date.getTime() + zone.offsetMs);
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
    hour: shifted.getUTCHours(),
    minute: shifted.getUTCMinutes(),
    second: shifted.getUTCSeconds(),
  };
}

/** Converts a wall-clock time in [zone] to the matching UTC instant. */
function wallToUtc(
  zone: Zone,
  parts: DateParts,
  hour: number,
  minute: number,
): Date {
  if (!zone.tz) {
    return new Date(
      Date.UTC(parts.year, parts.month - 1, parts.day, hour, minute) -
        zone.offsetMs,
    );
  }
  return wallTimeToUtc(parts, hour, minute, zone.tz);
}

const MONTH_LABELS = [
  "Jan",
  "Feb",
  "Mar",
  "Apr",
  "May",
  "Jun",
  "Jul",
  "Aug",
  "Sep",
  "Oct",
  "Nov",
  "Dec",
];

/** Short label used in alert bodies, e.g. "ET" or "UTC+5". */
function zoneLabel(zone: Zone): string {
  if (zone.tz) {
    switch (zone.tz) {
      case "America/New_York":
        return "ET";
      case "America/Chicago":
        return "CT";
      case "America/Denver":
        return "MT";
      case "America/Los_Angeles":
        return "PT";
      default:
        return zone.tz;
    }
  }
  const totalMinutes = Math.round(zone.offsetMs / 60000);
  const sign = totalMinutes >= 0 ? "+" : "-";
  const abs = Math.abs(totalMinutes);
  return `UTC${sign}${Math.floor(abs / 60)}${
    abs % 60 ? `:${pad2(abs % 60)}` : ""
  }`;
}

/** Wall-clock parts of [date] in [timeZone]. */
function zonedParts(date: Date, timeZone: string): DateParts & Time & {
  second: number;
} {
  const parts = formatterFor(timeZone).formatToParts(date);
  const read = (type: string) =>
    Number(parts.find((p) => p.type === type)?.value ?? "0");
  let hour = read("hour");
  if (hour === 24) hour = 0;
  return {
    year: read("year"),
    month: read("month"),
    day: read("day"),
    hour,
    minute: read("minute"),
    second: read("second"),
  };
}

/** Offset (ms) of [timeZone] at the given instant. */
function zoneOffsetMs(timeZone: string, date: Date): number {
  const p = zonedParts(date, timeZone);
  const asUtc = Date.UTC(
    p.year,
    p.month - 1,
    p.day,
    p.hour,
    p.minute,
    p.second,
  );
  const whole = Math.floor(date.getTime() / 1000) * 1000;
  return asUtc - whole;
}

/** Converts a wall-clock time in [timeZone] to the matching UTC instant. */
function wallTimeToUtc(
  parts: DateParts,
  hour: number,
  minute: number,
  timeZone: string,
): Date {
  const naive = Date.UTC(parts.year, parts.month - 1, parts.day, hour, minute);
  const firstOffset = zoneOffsetMs(timeZone, new Date(naive));
  let ts = naive - firstOffset;
  const secondOffset = zoneOffsetMs(timeZone, new Date(ts));
  if (secondOffset !== firstOffset) ts = naive - secondOffset;
  return new Date(ts);
}

function pad2(value: number): string {
  return value.toString().padStart(2, "0");
}

function dateKey(parts: DateParts): string {
  return `${parts.year}-${pad2(parts.month)}-${pad2(parts.day)}`;
}

function addDays(parts: DateParts, days: number): DateParts {
  const d = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days));
  return {
    year: d.getUTCFullYear(),
    month: d.getUTCMonth() + 1,
    day: d.getUTCDate(),
  };
}

function weekdayOf(parts: DateParts): number {
  return new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay();
}

function daysBetweenKeys(fromKey: string, toKey: string): number {
  const parse = (key: string) => {
    const [y, m, d] = key.split("-").map((v) => Number.parseInt(v, 10));
    return Date.UTC(y, m - 1, d);
  };
  return Math.round((parse(toKey) - parse(fromKey)) / 86400000);
}

/** "yyyy-MM-dd" (or an ISO timestamp) -> "yyyy-MM-dd", or null. */
function normalizeDateKey(value: unknown): string | null {
  if (typeof value !== "string" || value.trim().length < 10) return null;
  const head = value.trim().slice(0, 10);
  return /^\d{4}-\d{2}-\d{2}$/.test(head) ? head : null;
}

/** Parses and sorts `schedule_times` ("HH:mm"), ignoring invalid entries. */
function parseScheduleTimes(med: any): Time[] {
  const raw = med?.schedule_times;
  if (!Array.isArray(raw)) return [];

  const seen = new Set<number>();
  const times: Time[] = [];
  for (const entry of raw) {
    if (typeof entry !== "string") continue;
    const [hourRaw, minuteRaw] = entry.split(":");
    const hour = Number.parseInt(hourRaw ?? "", 10);
    const minute = Number.parseInt(minuteRaw ?? "0", 10);
    if (!Number.isFinite(hour) || !Number.isFinite(minute)) continue;
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) continue;
    const key = hour * 60 + minute;
    if (seen.has(key)) continue;
    seen.add(key);
    times.push({ hour, minute });
  }
  return times.sort((a, b) => a.hour * 60 + a.minute - (b.hour * 60 + b.minute));
}

/** Mirrors Medication.isScheduledOn in the Flutter app. */
function isScheduledOnDay(med: any, day: DateParts): boolean {
  const key = dateKey(day);
  const startKey = normalizeDateKey(med?.start_date);
  const endKey = normalizeDateKey(med?.end_date);

  if (startKey && key < startKey) return false;
  if (endKey && key > endKey) return false;

  switch ((med?.recurrence ?? "daily") as string) {
    case "daily":
      return true;
    case "every_other_day": {
      if (!startKey) return true;
      const diff = daysBetweenKeys(startKey, key);
      return diff >= 0 && diff % 2 === 0;
    }
    case "weekly": {
      const weekday = weekdayOf(day);
      const daysOfWeek = Array.isArray(med?.days_of_week)
        ? (med.days_of_week as number[]).map((d) => Number(d))
        : [];
      if (daysOfWeek.length === 0) {
        if (!startKey) return true;
        const startDay = new Date(
          Date.UTC(
            Number(startKey.slice(0, 4)),
            Number(startKey.slice(5, 7)) - 1,
            Number(startKey.slice(8, 10)),
          ),
        ).getUTCDay();
        return weekday === startDay;
      }
      return daysOfWeek.includes(weekday);
    }
    case "monthly": {
      if (!startKey) return true;
      return day.day === Number(startKey.slice(8, 10));
    }
    case "as_needed":
      return false;
    default:
      return true;
  }
}

/** Legacy fallback for rows without schedule_times: keep the wall-clock time. */
function nextSlotFromRecurrence(
  med: any,
  after: Date,
  zone: Zone,
): string | null {
  const local = partsIn(zone, after);
  const { hour, minute } = local;

  switch ((med?.recurrence ?? "daily") as string) {
    case "daily":
      return wallToUtc(zone, addDays(local, 1), hour, minute).toISOString();
    case "every_other_day":
      return wallToUtc(zone, addDays(local, 2), hour, minute).toISOString();
    case "weekly": {
      const daysOfWeek = Array.isArray(med?.days_of_week)
        ? (med.days_of_week as number[]).map((d) => Number(d)).sort((a, b) =>
          a - b
        )
        : [];
      if (daysOfWeek.length === 0) {
        return wallToUtc(zone, addDays(local, 7), hour, minute).toISOString();
      }
      const currentDay = weekdayOf(local);
      let found = daysOfWeek.find((d) => d > currentDay);
      if (found === undefined) found = daysOfWeek[0] + 7;
      return wallToUtc(
        zone,
        addDays(local, found - currentDay),
        hour,
        minute,
      ).toISOString();
    }
    case "monthly": {
      const next = addDays(local, 1);
      const shifted = new Date(
        Date.UTC(next.year, next.month - 1 + 1, next.day),
      );
      return wallToUtc(
        zone,
        {
          year: shifted.getUTCFullYear(),
          month: shifted.getUTCMonth() + 1,
          day: shifted.getUTCDate(),
        },
        hour,
        minute,
      ).toISOString();
    }
    default:
      return null;
  }
}

/**
 * The next dose slot strictly after [afterIso].
 *
 * Walks the schedule day by day (in the family's timezone) and returns the first
 * `schedule_times` entry later than [afterIso]. Remaining times on the same day
 * therefore win over "advance one day" — this is what makes multiple doses per
 * day work. Returns null when the course has ended.
 */
function nextSlotAfter(med: any, afterIso: string): string | null {
  const after = new Date(afterIso);
  if (Number.isNaN(after.getTime())) return null;

  const zone = resolveZone(med);
  const times = parseScheduleTimes(med);
  if (times.length === 0) {
    return nextSlotFromRecurrence(med, after, zone);
  }

  const startDay: DateParts = partsIn(zone, after);
  for (let offset = 0; offset < MAX_DAYS_AHEAD; offset++) {
    const day = addDays(startDay, offset);
    if (!isScheduledOnDay(med, day)) continue;

    for (const time of times) {
      const candidate = wallToUtc(zone, day, time.hour, time.minute);
      if (candidate.getTime() > after.getTime()) {
        return candidate.toISOString();
      }
    }
  }

  return null;
}

/**
 * Moves `scheduled_at` off [slotIso] to the next slot (or deactivates the
 * medication when the course has ended).
 *
 * The update is conditional on `scheduled_at` still being [slotIso], so when the
 * app logs a dose in the same second the cron silently loses the race and never
 * writes a bogus `missed` row. Returns true only when this caller moved the slot.
 */
async function advanceMedicationSchedule(
  supabase: Supabase,
  med: any,
  slotIso: string,
): Promise<{ moved: boolean; nextIso: string | null }> {
  const nextIso = nextSlotAfter(med, slotIso);

  const patch = nextIso === null
    ? { is_active: false, reminder_sent: true }
    : { scheduled_at: nextIso, reminder_sent: false, reminder_sent_at: null };

  const { data, error } = await supabase
    .from("medications")
    .update(patch)
    .eq("id", med.id)
    .eq("scheduled_at", slotIso)
    .select("id");

  if (error) {
    console.error("Failed to advance medication schedule:", error);
    return { moved: false, nextIso: null };
  }

  const moved = (data?.length ?? 0) > 0;
  if (moved) {
    console.log(
      "Advanced schedule for:",
      med.medication_name,
      "slot:",
      slotIso,
      "next:",
      nextIso ?? "(course finished)",
    );
  }
  return { moved, nextIso };
}

/**
 * Half the shortest gap between two doses, so the matching window can never
 * overlap a neighbouring slot. A 3-minute gap yields ~90 s.
 */
function slotMatchMs(med: any): number {
  const times = parseScheduleTimes(med);
  let minGapMs = Number.POSITIVE_INFINITY;
  for (let i = 1; i < times.length; i++) {
    const gap =
      (times[i].hour * 60 + times[i].minute) -
      (times[i - 1].hour * 60 + times[i - 1].minute);
    if (gap > 0) minGapMs = Math.min(minGapMs, gap * 60000);
  }
  if (!Number.isFinite(minGapMs)) return SLOT_MATCH_MS;
  return Math.max(0, Math.min(SLOT_MATCH_MS, minGapMs / 2 - 1000));
}

/**
 * Returns the taken / not_taken / skipped log recorded for the same dose slot,
 * or null.
 *
 * A log counts for the slot when its `scheduled_at` is the slot itself (within
 * `slotMatchMs`) or when the dose was actually taken from the slot up to the end
 * of the grace period. The window is deliberately narrow: with doses minutes
 * apart, a wide window let an earlier dose hide the missed record of a later one.
 */
async function findHandledLogForSlot(
  supabase: Supabase,
  med: any,
  slotIso: string,
): Promise<{ id: string; status: string } | null> {
  const slot = new Date(slotIso).getTime();
  if (Number.isNaN(slot)) return null;

  const tolerance = slotMatchMs(med);
  const fetchBand = SLOT_MATCH_MS + GRACE_PERIOD_MS + tolerance;

  const { data, error } = await supabase
    .from("dose_logs")
    .select("id, status, scheduled_at, taken_at")
    .eq("medication_id", med.id)
    .in("status", ["taken", "not_taken", "skipped"])
    .gte("scheduled_at", new Date(slot - fetchBand).toISOString())
    .lte("scheduled_at", new Date(slot + fetchBand).toISOString())
    .order("scheduled_at", { ascending: true });

  if (error) {
    console.error("Failed to check handled dose logs:", error);
    return null;
  }

  for (const row of data ?? []) {
    const loggedSlot = Date.parse(String(row.scheduled_at ?? ""));

    // A row that names its slot belongs to THAT slot only. Falling back to
    // `taken_at` here let a dose taken at 13:46 (logged for the 13:45 slot)
    // resolve the 13:42 slot as well, so that missed dose was never recorded or
    // alerted even though the dashboard still listed it as pending.
    if (!Number.isNaN(loggedSlot)) {
      if (Math.abs(loggedSlot - slot) <= tolerance) {
        return { id: row.id, status: row.status };
      }
      continue;
    }

    // Legacy rows written before dose logs carried `scheduled_at`: infer the
    // slot from when the dose was actually taken.
    const takenAt = Date.parse(String(row.taken_at ?? ""));
    if (
      !Number.isNaN(takenAt) &&
      takenAt >= slot - tolerance &&
      takenAt <= slot + GRACE_PERIOD_MS
    ) {
      return { id: row.id, status: row.status };
    }
  }

  return null;
}

/**
 * Re-arms `missed` dose_logs that are still unresolved but have `nag_active` off.
 *
 * Without this, a dose missed on a previous day only ever alerted during the day
 * it was due: the row keeps `nag_active = false` (written by an older cron, added
 * by hand while testing, or cleared by a client that never actually recorded the
 * dose), so Stage 3 skipped it forever while the dashboard still showed it as a
 * pending dose the user must log.
 *
 * A row is re-armed only when no taken / not_taken / skipped log exists for the
 * same slot, so resolved doses stay quiet. `last_nagged_at` is left untouched so
 * the one-time leader alert remains a one-time event.
 */
async function rearmDormantMissedDoses(
  supabase: Supabase,
  now: Date,
): Promise<number> {
  const lookbackCutoff = new Date(now.getTime() - MISSED_NAG_LOOKBACK_MS)
    .toISOString();

  const { data, error } = await supabase
    .from("dose_logs")
    .select("id, medication_id, scheduled_at")
    .eq("status", "missed")
    .eq("nag_active", false)
    .is("taken_at", null)
    .gte("scheduled_at", lookbackCutoff)
    .lte("scheduled_at", now.toISOString())
    .order("scheduled_at", { ascending: true })
    .limit(MAX_REPEATS_PER_RUN);

  if (error) {
    console.error("Failed to load dormant missed doses:", error);
    return 0;
  }
  if (!data || data.length === 0) return 0;

  const medCache = new Map<string, any | null>();
  let rearmed = 0;

  for (const log of data) {
    try {
      if (!log.medication_id) continue;

      let med = medCache.get(log.medication_id);
      if (med === undefined) {
        const { data: medRow, error: medErr } = await supabase
          .from("medications")
          .select("*")
          .eq("id", log.medication_id)
          .maybeSingle();
        if (medErr) {
          console.error("Failed to fetch medication for re-arm:", medErr);
        }
        med = medRow ?? null;
        medCache.set(log.medication_id, med);
      }

      if (!med || !med.is_active) continue;

      const handled = await findHandledLogForSlot(
        supabase,
        med,
        log.scheduled_at,
      );
      if (handled) continue;

      const { error: rearmErr } = await supabase
        .from("dose_logs")
        .update({ nag_active: true, last_alerted_at: null })
        .eq("id", log.id)
        .eq("status", "missed")
        .eq("nag_active", false)
        .is("taken_at", null);

      if (rearmErr) {
        console.error("Failed to re-arm missed dose:", rearmErr);
        continue;
      }
      rearmed++;
    } catch (e) {
      console.error("Missed-dose re-arm error:", e);
    }
  }

  if (rearmed > 0) {
    console.log(
      `[Stage3] Re-armed ${rearmed} unresolved missed dose(s) so they keep alerting until logged`,
    );
  }
  return rearmed;
}

// ---------- main handler ----------
// Exported so a single cron tick can be exercised against a fake client.
export async function runMedicationCron(supabase: Supabase): Promise<Response> {
  try {
    const now = new Date();
    const reminderLookahead = new Date(
      now.getTime() + Math.max(...PRE_DOSE_REMINDER_MINUTES) * 60000,
    );
    console.log("==== MEDICATION CRON START ====", now.toISOString());

    let rateLimitedThisRun = false;
    let advanced = 0;

    // ---------- STAGE 1: pre-dose reminders (T-15, T-10, T-5) ----------
    // Same cadence as the local notifications, but sent as pushes only when the
    // dose is not synced to the device (is_synced = false).
    const { data: dueSoon, error: dueSoonErr } = await supabase
      .from("medications")
      .select("*")
      .eq("is_active", true)
      .eq("reminder_sent", false)
      .not("scheduled_at", "is", null)
      .neq("recurrence", "as_needed")
      .gt("scheduled_at", now.toISOString())
      .lte("scheduled_at", reminderLookahead.toISOString());

    if (dueSoonErr) throw dueSoonErr;

    console.log("Reminders to send:", dueSoon?.length ?? 0);

    let remindersSent = 0;
    for (const med of dueSoon ?? []) {
      try {
        const slotIso = med.scheduled_at as string;
        const slotMs = Date.parse(slotIso);
        if (Number.isNaN(slotMs)) continue;

        // Which reminder mark (T-15 / T-10 / T-5) is due right now?
        const diffMs = slotMs - now.getTime();
        const dueOffset = PRE_DOSE_REMINDER_MINUTES.find((minutes) => {
          const target = minutes * 60000;
          return diffMs <= target && diffMs > target - PRE_DOSE_MARK_WINDOW_MS;
        });
        if (dueOffset === undefined) continue; // not on a reminder mark

        // A synced device schedules its own local 15/10/5 reminders; the cloud
        // must stay quiet so the user is not notified twice.
        if (med.is_synced === true) {
          console.log(
            `[LOCAL_SYNC_ACTIVE] Skipping T-${dueOffset} reminder for ${med.medication_name} (is_synced=true)`,
          );
          continue;
        }

        // Guard against a duplicate cron run inside the same minute.
        const lastReminderAt = Date.parse(String(med.reminder_sent_at ?? ""));
        if (
          !Number.isNaN(lastReminderAt) &&
          now.getTime() - lastReminderAt < PRE_DOSE_DEDUPE_MS
        ) {
          continue;
        }

        // A dose logged early (e.g. 8:50 for a 9:00 slot) must never be reminded.
        const handled = await findHandledLogForSlot(supabase, med, slotIso);
        if (handled) {
          console.log(
            `[Stage1] ${med.medication_name} already ${handled.status} for ${slotIso}; skipping reminder`,
          );
          await supabase
            .from("medications")
            .update({
              reminder_sent: true,
              reminder_sent_at: now.toISOString(),
            })
            .eq("id", med.id)
            .eq("scheduled_at", slotIso);
          continue;
        }

        const result = await notifyMedicationReminder(supabase, med);

        if (result.rateLimited) {
          rateLimitedThisRun = true;
          continue;
        }

        // Only stamp the time: `reminder_sent` stays false so the T-10 and T-5
        // marks still fire for this same dose.
        await supabase
          .from("medications")
          .update({
            reminder_sent_at: now.toISOString(),
          })
          .eq("id", med.id)
          .eq("scheduled_at", slotIso);

        remindersSent++;
        console.log(
          `T-${dueOffset} reminder processed for: ${med.medication_name} (slot ${slotIso})`,
        );
      } catch (e) {
        console.log("Reminder error:", e);
      }
    }

    // ---------- STAGE 2: mark missed (due time passed) ----------
    // Grace period gives the user time to log the dose before alerts are sent.
    const graceCutoff = new Date(now.getTime() - GRACE_PERIOD_MS).toISOString();

    // Any active medication where scheduled_at <= (now - 5 min) is overdue.
    // Does NOT depend on reminder_sent=true so missing FCM tokens or skipped Stage 1
    // never block overdue detection or leader alerts.
    const { data: overdue, error: overdueErr } = await supabase
      .from("medications")
      .select("*")
      .eq("is_active", true)
      .not("scheduled_at", "is", null)
      .neq("recurrence", "as_needed")
      .lte("scheduled_at", graceCutoff);

    if (overdueErr) throw overdueErr;

    console.log(
      "Overdue to mark missed (past 5-min grace period):",
      overdue?.length ?? 0,
    );

    // 1. Resolve every overdue slot first: advance the pointer, then record the
    //    missed dose. Both steps are race-safe, so a dose logged moments ago is
    //    never reported as missed.
    const processed: { med: any; slotIso: string }[] = [];
    const staleCutoffMs = now.getTime() - STALE_SLOT_MS;

    for (const med of overdue ?? []) {
      if (EXCLUDED_FAMILY_IDS.has(med.family_id)) continue;

      try {
        let slotIso = med.scheduled_at as string | null;

        // Catch up every overdue slot of this medication in one run. Doses can be
        // only minutes apart, so advancing a single slot per cron tick left the
        // later doses of the day without a missed record for a long time.
        for (let i = 0; i < MAX_SLOTS_PER_MED_PER_RUN && slotIso; i++) {
          const slotTime = Date.parse(slotIso);
          if (Number.isNaN(slotTime)) break;
          // Only slots past the grace period; later doses are handled later.
          if (slotTime > now.getTime() - GRACE_PERIOD_MS) break;

          const handled = await findHandledLogForSlot(supabase, med, slotIso);

          // Claim the slot before notifying. If the client logged the dose while
          // this run was reading rows, `scheduled_at` already changed and the
          // conditional update touches 0 rows -> no missed row, no missed push.
          const { moved, nextIso } = await advanceMedicationSchedule(
            supabase,
            med,
            slotIso,
          );
          if (!moved) {
            console.log(
              `[Stage2] Slot ${slotIso} of ${med.medication_name} already advanced; skipping`,
            );
            break;
          }
          advanced++;

          if (handled) {
            console.log(
              `[Stage2] ${med.medication_name} already ${handled.status} for ${slotIso}; advanced to next slot`,
            );
          } else if (slotTime < staleCutoffMs) {
            console.log(
              `[Stage2] Slot ${slotIso} of ${med.medication_name} is more than 12h stale; advanced without a missed alert`,
            );
          } else {
            const { error: doseLogErr } = await supabase
              .from("dose_logs")
              .upsert(
                {
                  medication_id: med.id,
                  user_id: med.assigned_to,
                  family_id: med.family_id,
                  scheduled_at: slotIso,
                  taken_at: null,
                  status: "missed",
                  nag_active: true,
                  last_alerted_at: now.toISOString(),
                  // Stamped below only when the leader alert actually succeeds, so
                  // Stage 3 can retry the one-time leader alert.
                  last_nagged_at: null,
                },
                {
                  onConflict: "medication_id,scheduled_at,status",
                  ignoreDuplicates: true,
                },
              );

            if (doseLogErr) {
              console.error("dose_logs insert error:", doseLogErr);
            }

            processed.push({ med, slotIso });
          }

          // Keep walking from the new pointer.
          med.scheduled_at = nextIso;
          slotIso = nextIso;
        }
      } catch (e) {
        console.log("Missed-marking error:", e);
      }
    }

    // 2. Group newly missed doses by sub-user (assigned_to)
    const subUserMap = new Map<
      string,
      { family_id: string | null; meds: { med: any; slotIso: string }[] }
    >();

    for (const entry of processed) {
      const userId = entry.med.assigned_to ?? "unassigned";
      if (!subUserMap.has(userId)) {
        subUserMap.set(userId, {
          family_id: entry.med.family_id ?? null,
          meds: [],
        });
      }
      subUserMap.get(userId)!.meds.push(entry);
    }

    // 3. Dispatch notifications:
    //    A) Senior and Student (care recipients) get their missed medication alert
    //    B) Leader and Monitor get EXACTLY ONE consolidated notification per sub-user
    const leaderNotifiedUsers = new Set<string>();

    if (subUserMap.size > 0) {
      const overdueProcessingPromises = Array.from(subUserMap.entries()).map(
        async ([subUserId, { family_id, meds }]) => {
          try {
            const recipients = await resolveFamilyRecipients(
              supabase,
              family_id,
              subUserId !== "unassigned" ? subUserId : null,
            );

            const targetRecipients =
              subUserId !== "unassigned" &&
                !recipients.leaders.includes(subUserId)
                ? [subUserId]
                : recipients.careRecipients;

            if (targetRecipients.length > 0) {
              for (const { med, slotIso } of meds) {
                const doseScheduledTime = new Date(slotIso).getTime();
                const isLocalNotificationExpired =
                  (now.getTime() - doseScheduledTime) >=
                    LOCAL_NOTIFICATION_EXPIRY_MS;

                if (isLocalNotificationExpired && med.is_synced === true) {
                  console.log(
                    `[SYNC_FAILOVER] Medication ${med.id} (${med.medication_name}) overdue >30m in Stage 2. Updating is_synced -> false.`,
                  );
                  await supabase
                    .from("medications")
                    .update({ is_synced: false })
                    .eq("id", med.id);
                  med.is_synced = false;
                }

                const userRes = await sendPushToUsers(
                  supabase,
                  targetRecipients,
                  "⚠️ Missed Medication",
                  `${med.medication_name} was not marked as taken`,
                  "medication_missed",
                  med.id, // Pass medicationId for sync filtering
                  isLocalNotificationExpired, // Bypass sync filter if local notifications expired
                );
                if (userRes.rateLimited) return { rateLimited: true };
              }
            }

            const medNames = [
              ...new Set(
                meds.map(({ med }) => med.medication_name).filter(Boolean),
              ),
            ];
            const leaderRes = await sendLeaderMissedAlert(
              supabase,
              family_id,
              subUserId !== "unassigned" ? subUserId : null,
              medNames,
            );

            if (leaderRes.ok) {
              leaderNotifiedUsers.add(subUserId);
            } else if (leaderRes.rateLimited) {
              return { rateLimited: true };
            }

            return { ok: true };
          } catch (e) {
            console.error(
              `Error notifying missed meds for sub-user ${subUserId}:`,
              e,
            );
            return { ok: false };
          }
        },
      );

      const overdueResults = await Promise.all(overdueProcessingPromises);
      if (overdueResults.some((r) => r && r.rateLimited)) {
        rateLimitedThisRun = true;
      }
    }

    // 4. Stamp the one-time leader alert on the newly recorded missed doses.
    for (const { med, slotIso } of processed) {
      const subUserKey = med.assigned_to ?? "unassigned";
      if (!leaderNotifiedUsers.has(subUserKey)) continue;

      const { error: stampErr } = await supabase
        .from("dose_logs")
        .update({ last_nagged_at: now.toISOString() })
        .eq("medication_id", med.id)
        .eq("scheduled_at", slotIso)
        .eq("status", "missed");

      if (stampErr) {
        console.error("Failed to stamp last_nagged_at:", stampErr);
      }
    }

    // ---------- STAGE 3: repeat missed alerts until logged ----------
    // Leader & monitor: NOT spammed here! Notified only one time per missed batch!
    // Senior & student: Alerted repeatedly until dose is logged as taken!
    let repeatsSent = 0;

    if (!rateLimitedThisRun) {
      // Bring back missed doses from earlier days that are still unlogged but had
      // their nag flag turned off, so they keep notifying until logged.
      await rearmDormantMissedDoses(supabase, now);

      const repeatCutoff = new Date(now.getTime() - REPEAT_GAP_MS)
        .toISOString();

      const { data: missedLogs, error: missedLogsErr } = await supabase
        .from("dose_logs")
        .select(
          "id, medication_id, user_id, family_id, scheduled_at, taken_at, status, last_alerted_at, last_nagged_at",
        )
        .eq("status", "missed")
        .eq("nag_active", true)
        .is("taken_at", null)
        .lte("scheduled_at", now.toISOString())
        .or(`last_alerted_at.is.null,last_alerted_at.lte.${repeatCutoff}`)
        .order("scheduled_at", { ascending: true })
        .limit(MAX_REPEATS_PER_RUN);

      if (missedLogsErr) throw missedLogsErr;

      console.log(
        "Missed doses needing repeat alerts:",
        missedLogs?.length ?? 0,
      );

      if (missedLogs && missedLogs.length > 0) {
        // Fallback / One-Time Leader Alert:
        // If leaders have not been notified for a sub-user's active missed doses
        // (last_nagged_at is NULL OR from a historical failed run before
        // HISTORICAL_FIX_CUTOFF), send EXACTLY ONE consolidated notification to
        // leaders and stamp last_nagged_at with now.
        const unalertedSubUsers = new Map<
          string,
          { family_id: string | null; logIds: string[]; medIds: string[] }
        >();

        for (const log of missedLogs) {
          const isUnalerted = log.last_nagged_at === null ||
            new Date(log.last_nagged_at) < new Date(HISTORICAL_FIX_CUTOFF);

          if (isUnalerted && log.user_id) {
            if (!unalertedSubUsers.has(log.user_id)) {
              unalertedSubUsers.set(log.user_id, {
                family_id: log.family_id,
                logIds: [],
                medIds: [],
              });
            }
            const entry = unalertedSubUsers.get(log.user_id)!;
            entry.logIds.push(log.id);
            if (log.medication_id) entry.medIds.push(log.medication_id);
          }
        }

        for (
          const [subUserId, { family_id, logIds, medIds }] of unalertedSubUsers
            .entries()
        ) {
          try {
            const { data: meds } = await supabase
              .from("medications")
              .select("medication_name")
              .in("id", medIds);

            const medNames = (meds ?? [])
              .map((m: any) => m.medication_name)
              .filter(Boolean);

            const leaderRes = await sendLeaderMissedAlert(
              supabase,
              family_id,
              subUserId,
              medNames,
            );

            if (leaderRes.ok) {
              // Stamp last_nagged_at so the leader is NEVER alerted again for these doses
              await supabase
                .from("dose_logs")
                .update({ last_nagged_at: now.toISOString() })
                .in("id", logIds);

              console.log(
                `[Stage3] Leader notified once for sub-user ${subUserId} (${logIds.length} doses)`,
              );
            }

            if (leaderRes.rateLimited) {
              rateLimitedThisRun = true;
              break;
            }
          } catch (e) {
            console.error(
              `Error notifying leader in Stage 3 for sub-user ${subUserId}:`,
              e,
            );
          }
        }
      }

      // Repeat alerts go to SENIOR and STUDENT ONLY until logged!
      const repeatPromises = (missedLogs ?? []).map(async (log) => {
        try {
          if (EXCLUDED_FAMILY_IDS.has(log.family_id)) {
            return { ok: false };
          }

          // Medication must still exist and be active
          const { data: med, error: medErr } = await supabase
            .from("medications")
            .select("*")
            .eq("id", log.medication_id)
            .maybeSingle();

          if (medErr) {
            console.error("Failed to fetch medication:", medErr);
            return { ok: false };
          }

          if (!med || !med.is_active) {
            await supabase
              .from("dose_logs")
              .update({ nag_active: false })
              .eq("id", log.id);
            return { ok: false };
          }

          // Stop as soon as THIS slot is handled. Scoped to the slot window so a
          // later dose being taken can never silence an earlier missed dose (and
          // vice versa).
          const handled = await findHandledLogForSlot(
            supabase,
            med,
            log.scheduled_at,
          );
          if (handled) {
            await supabase
              .from("dose_logs")
              .update({ nag_active: false })
              .eq("id", log.id);
            console.log(
              `[Stage3] Dose ${log.id} resolved as ${handled.status}; stopping repeats`,
            );
            return { ok: false };
          }

          // Intermittent medications only repeat every 30 minutes. The query
          // above already excludes anything alerted in the last 50 s, so this
          // check simply leaves the row untouched (last_alerted_at is not
          // re-stamped) until its 30-minute window opens again.
          const lastAlertedAt = Date.parse(String(log.last_alerted_at ?? ""));
          if (
            !Number.isNaN(lastAlertedAt) &&
            now.getTime() - lastAlertedAt < repeatGapMs(med)
          ) {
            return { ok: false };
          }

          // Check if local notification window has expired (30 mins from dose scheduled_at)
          const doseScheduledTime = new Date(log.scheduled_at).getTime();
          const isLocalNotificationExpired =
            (now.getTime() - doseScheduledTime) >= LOCAL_NOTIFICATION_EXPIRY_MS;

          if (isLocalNotificationExpired && med.is_synced === true) {
            console.log(
              `[SYNC_FAILOVER] Medication ${med.id} (${med.medication_name}) missed for >30m. Updating is_synced -> false to enable remote pushes.`,
            );
            const { error: syncUpdateErr } = await supabase
              .from("medications")
              .update({ is_synced: false })
              .eq("id", med.id);

            if (syncUpdateErr) {
              console.error(
                `[SYNC_FAILOVER] Failed to update is_synced for med ${med.id}:`,
                syncUpdateErr,
              );
            } else {
              med.is_synced = false;
            }
          }

          // Claim the alert first so overlapping runs don't send it twice
          const { data: claimedLog, error: claimErr } = await supabase
            .from("dose_logs")
            .update({ last_alerted_at: now.toISOString() })
            .eq("id", log.id)
            .eq("status", "missed")
            .eq("nag_active", true)
            .is("taken_at", null)
            .select("id")
            .maybeSingle();

          if (claimErr) {
            console.error("Could not claim missed alert:", claimErr);
            return { ok: false };
          }
          if (!claimedLog) return { ok: false };

          // Find recipients: senior and student ONLY
          const recipients = await resolveFamilyRecipients(
            supabase,
            log.family_id,
            log.user_id,
          );

          // Target is strictly the assigned senior/student for this medication
          let repeatTargets: string[] = [];
          if (log.user_id && !recipients.leaders.includes(log.user_id)) {
            repeatTargets = [log.user_id];
          } else if (recipients.careRecipients.length > 0) {
            repeatTargets = recipients.careRecipients;
          }

          if (repeatTargets.length === 0) {
            console.log(
              `[Stage3] No senior/student found for log ${log.id}, skipping repeat`,
            );
            return { ok: false };
          }

          const medName = med.medication_name ?? "A medication";
          const title = "⚠️ Medication Still Not Taken";

          const scheduledDate = new Date(log.scheduled_at);
          const zone = resolveZone(med);
          const scheduledParts = partsIn(zone, scheduledDate);

          const formattedDate =
            `${MONTH_LABELS[scheduledParts.month - 1]} ${
              pad2(scheduledParts.day)
            }, ${scheduledParts.year}`;

          const hour12 = scheduledParts.hour % 12 === 0
            ? 12
            : scheduledParts.hour % 12;
          const formattedTime = `${pad2(hour12)}:${
            pad2(scheduledParts.minute)
          } ${scheduledParts.hour < 12 ? "AM" : "PM"}`;

          const timezoneLabel = zoneLabel(zone);

          const body =
            `${medName} scheduled medication has still not been marked as taken.\n` +
            `Scheduled: ${formattedDate} at ${formattedTime} (${timezoneLabel})`;

          const sendStartedAt = new Date();
          console.log(
            `[Stage3] Sending repeat missed alert to senior/student (${repeatTargets.length}: ${
              repeatTargets.join(", ")
            }) | med="${medName}" log=${log.id} ` +
              `scheduled_at=${log.scheduled_at} sending_at=${sendStartedAt.toISOString()}`,
          );

          const result = await sendPushToUsers(
            supabase,
            repeatTargets,
            title,
            body,
            "medication_missed",
            log.medication_id, // Pass medicationId for sync filtering
            isLocalNotificationExpired, // Bypass sync filter if local notifications expired (>30m)
          );

          if (result.rateLimited) {
            return { rateLimited: true };
          }

          const sentAt = new Date();
          console.log(
            `[Stage3] Repeat alert sent | med="${medName}" log=${log.id} took=${
              sentAt.getTime() - sendStartedAt.getTime()
            }ms`,
          );
          return { ok: true };
        } catch (e) {
          console.error("Repeated missed alert error:", e);
          return { ok: false };
        }
      });

      const repeatResults = await Promise.all(repeatPromises);
      repeatsSent = repeatResults.filter((r) => r.ok).length;
      if (repeatResults.some((r) => r && r.rateLimited)) {
        rateLimitedThisRun = true;
      }
    } else {
      console.log("Rate limited earlier in this run, skipping Stage 3");
    }

    return new Response(
      JSON.stringify({
        success: true,
        reminders_sent: remindersSent,
        scheduled_advanced: advanced,
        marked_missed: processed.length,
        repeats_sent: repeatsSent,
      }),
      { headers: { "Content-Type": "application/json" } },
    );
  } catch (e) {
    console.log("ERROR:", e);
    return new Response(JSON.stringify({ error: (e as Error).message }), {
      status: 500,
    });
  }
}

serve(() =>
  runMedicationCron(
    createClient(
      Deno.env.get("PROJECT_URL")!,
      Deno.env.get("SERVICE_ROLE_KEY")!,
    ),
  )
);
