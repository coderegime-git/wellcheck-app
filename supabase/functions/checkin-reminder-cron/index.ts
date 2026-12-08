import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

// Grace window after the scheduled time. The app keeps showing "Time to check
// in!" for this long and only then shows the missed card, so the family alert
// must fire at the same point. Keep in sync with
// Constants.checkInGracePeriod in lib/config/constants.dart.
const MISSED_GRACE_MINUTES = 15;

// Emergency escalation repeats at this gap until the check-in is resolved.
// The cron runs about once a minute, so 1 = one escalation per run.
const EMERGENCY_REPEAT_MINUTES = 1;

// ---------- helpers ----------

function computeNextOccurrence(schedule: any): Date | null {
  const nextDate = new Date(schedule.scheduled_at);

  switch (schedule.recurrence) {
    case "daily":
      nextDate.setDate(nextDate.getDate() + 1);
      return nextDate;

    case "every_other_day":
      nextDate.setDate(nextDate.getDate() + 2);
      return nextDate;

    case "weekly": {
      const days = (schedule.days_of_week ?? [])
        .slice()
        .sort((a: number, b: number) => a - b);

      if (days.length === 0) {
        nextDate.setDate(nextDate.getDate() + 7);
      } else {
        const currentDay = nextDate.getDay();
        let found: number | null = null;
        for (const d of days) {
          if (d > currentDay) {
            found = d;
            break;
          }
        }
        if (found === null) found = days[0] + 7;
        nextDate.setDate(nextDate.getDate() + (found - currentDay));
      }
      return nextDate;
    }

    case "monthly":
      nextDate.setMonth(nextDate.getMonth() + 1);
      return nextDate;

    default:
      // one-time schedule — nothing to reschedule
      return null;
  }
}

async function getFamilyRecipients(
  supabase: any,
  familyId: string,
  roles: string[]
) {
  const { data, error } = await supabase
    .from("family_members")
    .select("user_id, role")
    .eq("family_id", familyId);

  if (error) {
    console.log("Recipient error:", error);
    return [];
  }
  return (data ?? []).filter((m: any) => roles.includes(m.role));
}

async function sendPush(supabase: any, userId: string, payload: Record<string, unknown>) {
  if (!userId) return;
  const res = await supabase.functions.invoke("push-router", {
    body: { target_user_id: userId, ...payload },
  });
  if (res.error) {
    console.log(`Push FAILED for ${userId}:`, res.error.context?.status);
  } else {
    console.log(`Push sent to ${userId}`);
  }
}

// ---------- main ----------

serve(async () => {
  try {
    const supabase = createClient(
      Deno.env.get("PROJECT_URL")!,
      Deno.env.get("SERVICE_ROLE_KEY")!
    );

    const now = new Date();
    const reminderTime = new Date(now.getTime() + 2 * 60 * 1000).toISOString();
    // Only call it missed once the grace window has passed — before that the
    // user still sees "Time to check in!" and the family is not alerted.
    const missedThreshold = new Date(
      now.getTime() - MISSED_GRACE_MINUTES * 60 * 1000
    ).toISOString();
    // First emergency escalation 1 minute after the missed alert.
    const emergencyThreshold = new Date(
      now.getTime() - (MISSED_GRACE_MINUTES + EMERGENCY_REPEAT_MINUTES) * 60 * 1000
    ).toISOString();

    console.log("Current UTC:", now.toISOString());
    console.log("Reminder cutoff:", reminderTime);
    console.log(
      `Missed cutoff (${MISSED_GRACE_MINUTES} min grace):`,
      missedThreshold
    );
    console.log(
      `Emergency cutoff (${MISSED_GRACE_MINUTES + EMERGENCY_REPEAT_MINUTES} min):`,
      emergencyThreshold
    );

    // ---------- Stage 1: upcoming reminders (unchanged) ----------
    const { data: schedules, error: reminderError } = await supabase
      .from("checkin_schedules")
      .select("*")
      .eq("is_active", true)
      .eq("is_completed", false)
      .eq("reminder_sent", false)
      .lte("scheduled_at", reminderTime);

    if (reminderError) throw reminderError;

    for (const schedule of schedules ?? []) {
      console.log("Reminder:", schedule.id);

      const pushRes = await sendPush(supabase, schedule.assigned_user_id, {
        title: "⏰ Check-In Reminder",
        body: "It's time to complete your check-in.",
        action: "checkin_reminder",
        schedule,
      });
      console.log("Reminder push response:", pushRes);

      await supabase
        .from("checkin_schedules")
        .update({
          reminder_sent: true,
          reminder_sent_at: new Date().toISOString(),
        })
        .eq("id", schedule.id);
    }

    // ---------- Stage 2: Tier 1 — missed after the grace window ----------
    // Notifies assigned user + leader/monitor, and tells the ASSIGNED USER's
    // device to start the nonstop alarm. Does NOT advance the schedule yet —
    // scheduled_at must stay put so Stage 3 can still catch it at the
    // escalation mark (grace + 5 min).
    const { data: missedSchedules, error: missedError } = await supabase
      .from("checkin_schedules")
      .select("*")
      .eq("is_active", true)
      .eq("is_completed", false)
      .eq("missed_alert_sent", false)
      .lt("scheduled_at", missedThreshold);

    if (missedError) throw missedError;

    console.log("Missed (tier 1) schedules:", missedSchedules?.length);

    for (const schedule of missedSchedules ?? []) {
      console.log("Missed check-in (tier 1):", schedule.id);

      const recipients = await getFamilyRecipients(supabase, schedule.family_id, [
        "leader",
        "monitor",
      ]);

      const uniqueUsers = [
        ...new Map(
          [...recipients, { user_id: schedule.assigned_user_id, role: "assigned" }].map(
            (u) => [u.user_id, u]
          )
        ).values(),
      ];

      for (const member of uniqueUsers) {
        if (!member.user_id) continue;
        const isAssigned = member.user_id === schedule.assigned_user_id;

        await sendPush(supabase, member.user_id, {
          title: "🚨 Missed Check-In",
          body: `${schedule.assigned_user_name} missed their scheduled check-in.`,
          action: "checkin_missed",
          schedule_id: schedule.id,
          assigned_user_id: schedule.assigned_user_id,
          // Client app: if alarm=true, start the looping alarm sound/vibration
          // until the user completes the check-in.
          alarm: isAssigned,
          alarm_type: isAssigned ? "self_missed" : undefined,
        });
      }

      // await supabase.from("check_ins").insert({
      //   family_id: schedule.family_id,
      //   user_id: schedule.assigned_user_id,
      //   status_message: "Missed check-in",
      // });
const { error: checkInError } = await supabase
  .from("check_ins")
  .insert({
    family_id: schedule.family_id,
    user_id: schedule.assigned_user_id,
    status_message: "Missed check-in",
  });

if (checkInError) {
  console.error(
    `Failed to create missed check-in for schedule ${schedule.id}:`,
    checkInError
  );
  if (
    checkInError.code === "23503" &&
    (
      checkInError.message.includes("check_ins_family_id_fkey") ||
      checkInError.message.includes("check_ins_user_id_fkey")
    )
  ) {
    console.log(
      `Deactivating stale schedule ${schedule.id}`
    );

    await supabase
      .from("checkin_schedules")
      .update({
        is_active: false,
      })
      .eq("id", schedule.id);
  }

  // Do not mark the schedule as processed if the check-in
  // record could not be created.
  continue;
}
      await supabase
        .from("checkin_schedules")
        .update({
          missed_alert_sent: true,
          missed_alert_sent_at: new Date().toISOString(),
        })
        .eq("id", schedule.id);
    }

    // ---------- Stage 3: repeating emergency escalation every 1 min ----------
// Fires 1 min after the missed alert, then every minute again, until the
// schedule is resolved (is_completed=true, or scheduled_at moved into the
// future by a check-in).
const emergencyRepeatCutoff = new Date(
  now.getTime() - EMERGENCY_REPEAT_MINUTES * 60 * 1000
).toISOString();

const { data: emergencySchedules, error: emergencyError } = await supabase
  .from("checkin_schedules")
  .select("*")
  .eq("is_active", true)
  .eq("is_completed", false)
  .lt("scheduled_at", emergencyThreshold)
  .or(`last_emergency_alert_at.is.null,last_emergency_alert_at.lt.${emergencyRepeatCutoff}`);

if (emergencyError) throw emergencyError;
console.log("Emergency (repeating) schedules:", emergencySchedules?.length);

for (const schedule of emergencySchedules ?? []) {
  console.log("EMERGENCY (repeat):", schedule.id);
  const recipients = await getFamilyRecipients(supabase, schedule.family_id, ["leader", "monitor"]);

 for (const member of recipients) {
    if (!member.user_id || member.user_id === schedule.assigned_user_id) continue;
    await sendPush(supabase, member.user_id, {
      title: "🆘 EMERGENCY: Still No Check-In",
      body:`${schedule.assigned_user_name} still has not checked in.`,
      action: "checkin_emergency",
      schedule_id: schedule.id,
      assigned_user_id: schedule.assigned_user_id,
      alarm: true,
      alarm_type: "emergency_escalation",
    });
  }

  // await supabase.from("check_ins").insert({
  //   family_id: schedule.family_id,
  //   user_id: schedule.assigned_user_id,
  //   status_message: "Emergency escalation - repeated no-check-in alert",
  // });
const { error: checkInError } = await supabase
  .from("check_ins")
  .insert({
    family_id: schedule.family_id,
    user_id: schedule.assigned_user_id,
    status_message: "Emergency escalation - repeated no-check-in alert",
  });

if (checkInError) {
  console.error(
    `Failed to create emergency check-in for schedule ${schedule.id}:`,
    checkInError
  );
  if (
    checkInError.code === "23503" &&
    (
      checkInError.message.includes("check_ins_family_id_fkey") ||
      checkInError.message.includes("check_ins_user_id_fkey")
    )
  ) {
    console.log(
      `Deactivating stale schedule ${schedule.id}`
    );

    await supabase
      .from("checkin_schedules")
      .update({
        is_active: false,
      })
      .eq("id", schedule.id);
  }

  continue;
}
  // Only stamp the repeat timer — do NOT advance scheduled_at or complete here.
  // That only happens when the user actually checks in (Flutter side).
  await supabase
    .from("checkin_schedules")
    .update({ last_emergency_alert_at: new Date().toISOString() })
    .eq("id", schedule.id);
}

    return new Response(
      JSON.stringify({
        success: true,
        remindersSent: schedules?.length ?? 0,
        missedTier1: missedSchedules?.length ?? 0,
        emergencyTier2: emergencySchedules?.length ?? 0,
      }),
      { headers: { "Content-Type": "application/json" } }
    );
  } catch (e) {
    console.log("ERROR:", e);
    return new Response(JSON.stringify({ error: e.message }), { status: 500 });
  }
});