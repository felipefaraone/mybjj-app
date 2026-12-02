// supabase/functions/_shared/challenge_emails.ts
//
// Challenge Day "your opponent is ready" email (migration 197, mock x1). Sent by
// trial-emails from public.challenge_email_candidates(now): one per pending fighter
// side x recipient, period_key = the fight id. Adults get it themselves; for a kid it
// goes to the guardians, naming the child by first name.
// The words live here; the look is _shared/email_layout.ts.

import { renderLayout, type LayoutBlock } from "./email_layout.ts";
import { unsubLink } from "./unsub_link.ts";

export const CHALLENGE_SUBJECT = "Your Challenge Day opponent is ready";
// 203: a member a coach added through "Not signed up yet" (is_invite).
export const CHALLENGE_INVITE_SUBJECT = "Challenge Day invite";
export const APP_URL = "https://mybjj-app.com/";

export type ChallengeCand = {
  fight_id: string; entry_id: string; student_id: string; event_id: string; period_key: string;
  recipient: string; recipient_name: string | null; is_guardian: boolean; first_name: string | null;
  opponent_name: string | null; opponent_gym: string | null; opponent_belt: string | null;
  opponent_degree: number | null; opponent_prog: string | null;
  event_date: string; pullouts_close_on: string | null; unit_name: string | null;
  attempt_status: string | null;
  is_invite?: boolean | null;   // 203, last column of challenge_email_candidates; absent before 203
};

const DOW = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const MONTH = ["January", "February", "March", "April", "May", "June", "July", "August",
  "September", "October", "November", "December"];
// 'YYYY-MM-DD' -> "Saturday 13 December" (the app's event date format)
export function fmtLongDate(dateStr: string): string {
  const d = new Date(String(dateStr).slice(0, 10) + "T00:00:00Z");
  return DOW[d.getUTCDay()] + " " + d.getUTCDate() + " " + MONTH[d.getUTCMonth()];
}

// Belt key (BA / BK, as 191 stores it) -> "blue belt", "grey and white belt".
export function beltLabel(belt: string | null): string | null {
  const b = String(belt || "").trim().toLowerCase();
  if (!b) return null;
  return b.split("/").map((x) => x.trim()).filter(Boolean).join(" and ") + " belt";
}

// Unsubscribe: signed for 'challenge' (202: email_optouts.kind accepts it and
// email-unsubscribe takes it), so it stops Challenge Day emails only.
// challenge_email_candidates reads email_recipients_for_student(…,'challenge'), which
// drops an address opted out of 'challenge' or 'all'. The page still offers "Stop all
// emails" through sig_all.
export const CHALLENGE_UNSUB_PROMPT = "Don't want Challenge Day emails?";
export function challengeUnsubUrl(secret: string | undefined | null, email: string): Promise<string | null> {
  return unsubLink(secret, email, "challenge");
}

const firstWord = (s: string | null) => String(s || "").trim().split(/\s+/)[0] || "";

export function renderChallengeEmail(c: ChallengeCand, unsubscribeUrl: string | null) {
  const kid = firstWord(c.first_name) || "your child";
  const who = c.is_guardian ? kid : "you";
  const greetName = c.is_guardian ? firstWord(c.recipient_name) : firstWord(c.first_name);
  const greeting = greetName ? `Hi ${greetName},` : "Hi,";
  const opp = String(c.opponent_name || "").trim() || "an opponent";
  const belt = beltLabel(c.opponent_belt);
  const from = (c.opponent_gym ? ` from ${String(c.opponent_gym).trim()}` : "") + (belt ? ` (${belt})` : "");
  const date = fmtLongDate(c.event_date);
  const invite = c.is_invite === true;
  const subject = invite ? CHALLENGE_INVITE_SUBJECT : CHALLENGE_SUBJECT;
  // 203: the invitation's words (same as the app notification); a kid's opponent name
  // ends in "L." already, so no second full stop.
  const oppEnd = (s: string) => s + (s.endsWith(".") ? "" : ".");
  const matched = invite
    ? (c.is_guardian
      ? `A coach thinks ${kid} would be a good match for ${oppEnd(opp + from)} Challenge Day is on ${date}.`
      : `A coach thinks you'd be a good match for ${oppEnd(opp + from)} Challenge Day is on ${date}.`)
    : `A coach matched ${who} with ${opp}${from} for Challenge Day on ${date}.`;
  const action = invite
    ? (c.is_guardian
      ? `Want ${kid} to fight? Open the app to confirm, or tap Can't make it.`
      : "Want to fight? Open the app to confirm, or tap Can't make it.")
    : c.is_guardian
    ? `Open the app to confirm, or tap Can't make it if ${kid} can't fight.`
    : "Open the app to confirm, or tap Can't make it if you can't fight.";
  const why = invite
    ? (c.is_guardian
      ? `You're getting this because a coach invited ${kid} to Challenge Day at myBJJ.`
      : "You're getting this because a coach invited you to Challenge Day at myBJJ.")
    : c.is_guardian
    ? `You're getting this because ${kid} signed up for Challenge Day at myBJJ.`
    : "You're getting this because you signed up for Challenge Day at myBJJ.";

  const blocks: LayoutBlock[] = [
    { t: "p", parts: [greeting] },
    { t: "p", parts: [matched] },
    { t: "p", parts: [action] },
    { t: "button", label: "Open myBJJ", href: APP_URL, primary: true },
  ];
  const html = renderLayout({
    subject,
    blocks,
    footer: { academy: c.unit_name || null, why, unsubscribeUrl, unsubscribePrompt: CHALLENGE_UNSUB_PROMPT },
  });
  const text = [greeting, "", matched, "", action, "", `Open myBJJ: ${APP_URL}`, "", why,
    ...(unsubscribeUrl ? [`${CHALLENGE_UNSUB_PROMPT} Unsubscribe: ${unsubscribeUrl}`] : [])].join("\n");
  return { subject, html, text };
}

// Made-up fighter for dry-run samples and test sends. Never a real person.
export function challengeFixture(recipient: string, guardian: boolean): ChallengeCand {
  return {
    fight_id: "sample", entry_id: "sample", student_id: "sample", event_id: "sample", period_key: "sample",
    recipient, recipient_name: guardian ? "Sam Parent" : "Lucas", is_guardian: guardian,
    first_name: guardian ? "Leo" : "Lucas",
    opponent_name: guardian ? "Noah K." : "Daniel Price", opponent_gym: "Neutral Bay",
    opponent_belt: guardian ? "grey/white" : "blue", opponent_degree: 0, opponent_prog: guardian ? "kids" : "adult",
    event_date: "2026-12-12", pullouts_close_on: "2026-12-09", unit_name: "Camperdown", attempt_status: null,
  };
}
