// supabase/functions/_shared/sent_today.ts
//
// THE "emails already sent today" count for the batch senders (trial-emails,
// mia-emails, engagement-emails), so EMAIL_DAILY_CAP means the same thing in all
// three. Today = the Sydney calendar day, from Sydney midnight to `now`.
// Source: public.email_sends rows with status 'sent' and sent_at in that window.
// One EMAIL per (address, sent_at): a grouped email (a guardian's kids, a monthly
// recap) writes one row per student, all with the same sent_at.
// `all` counts every kind; `byKind` splits the same count by email_sends.kind
// ('mia' / 'trial' / 'monthly_recap', the check from migrations 137 and 139).
// Mail that never writes email_sends (Auth SMTP magic links, trial-booking
// confirmations, send-waiver-link, notify-feedback) is NOT in either number.
// A read error throws; callers already answer "read failed" for that.

const SYDNEY_TZ = "Australia/Sydney";
const PAGE = 1000; // PostgREST row cap: paginated

// Midnight today in Sydney, as an instant.
export function sydneyMidnight(now: Date): Date {
  const parts = Object.fromEntries(new Intl.DateTimeFormat("en-CA", {
    timeZone: SYDNEY_TZ, year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  }).formatToParts(now).map((p) => [p.type, p.value]));
  const wallAsUtc = Date.UTC(+parts.year, +parts.month - 1, +parts.day, +parts.hour, +parts.minute, +parts.second);
  const offset = wallAsUtc - Math.floor(now.getTime() / 1000) * 1000;
  return new Date(Date.UTC(+parts.year, +parts.month - 1, +parts.day) - offset);
}

export type SentToday = { all: number; byKind: Record<string, number> };

// deno-lint-ignore no-explicit-any
export async function emailsSentToday(sb: any, now: Date): Promise<SentToday> {
  const midnight = sydneyMidnight(now);
  const rows: { kind: string; recipient_email: string; sent_at: string }[] = [];
  for (let page = 0; page < 50; page++) {
    const from = page * PAGE;
    const { data, error } = await sb.from("email_sends").select("kind, recipient_email, sent_at")
      .eq("status", "sent").gte("sent_at", midnight.toISOString()).lte("sent_at", now.toISOString())
      .order("sent_at", { ascending: true }).order("id", { ascending: true }).range(from, from + PAGE - 1);
    if (error) throw new Error(error.message || String(error));
    const got = (data || []) as typeof rows;
    rows.push(...got);
    if (got.length < PAGE) break;
  }
  const email = (r: { recipient_email: string; sent_at: string }) =>
    String(r.recipient_email).toLowerCase() + "|" + new Date(r.sent_at).getTime();
  const perKind = new Map<string, Set<string>>();
  for (const r of rows) {
    const k = String(r.kind);
    (perKind.get(k) || perKind.set(k, new Set()).get(k)!).add(email(r));
  }
  return {
    all: new Set(rows.map(email)).size,
    byKind: Object.fromEntries([...perKind].map(([k, s]) => [k, s.size])),
  };
}
