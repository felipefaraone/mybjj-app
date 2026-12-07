/* trial-rules.js — THE trial rules, one copy, shared by:
 *   /trial.html                      (the booking wizard)
 *   /mybjj-next-class-embed.html     (the "Next class" block on mybjj.com.au, via iframe)
 * PRODUCTION FILE. Both pages load it with ?v=N; bump N in BOTH <script> tags when
 * this file changes. (The app's service worker, when present on this origin, serves
 * non-HTML files cache-first, so a new N is what makes browsers fetch the new copy.)
 *
 * What lives here: the class copy map (titles, descriptions, age ranges, the
 * alev:Kids relabel), the TRIAL_TYPES allow-list, and the slot projection in
 * Australia/Sydney. Pure functions, no DOM, no fetch. Exposed as window.MyBJJTrial
 * (and module.exports under node, for the tests).
 *
 * TWINS (not shared, separate runtime; keep them in step by hand):
 *   supabase/functions/trial-booking/index.ts
 *     TRIAL_TYPE_CODES  — the server-side allow-list, the real control.
 *     classLabel()      — the email's class names (jmma -> Kids MMA, jun -> Kids BJJ,
 *                         alev+Kids -> Teens BJJ).
 *     BOOKING_HORIZON_DAYS — how far ahead the server accepts a class_date (35: one
 *                         day of slack past trialSlots' last day, today+34).
 */
(function(root){
  "use strict";

  var SYDNEY_TZ = "Australia/Sydney";

  // ---- static COPY MAP ------------------------------------------------------
  // Copy for the class cards: optional display `title` (overrides the timetable's
  // type_label), gradient, description and age hint. Keyed on `type_code` OR, for
  // the few classes whose label depends on who's in the room, `type_code:audience`
  // (see copyFor() — specific pair wins, plain type_code is the fallback). A
  // type_code with no entry still renders (type_label + neutral gradient, no
  // description). We NEVER invent a card for a type that isn't in the timetable.
  //
  // DISPLAY-LAYER PATCH over a DATA problem: Camperdown's Teens BJJ (13+) is
  // stored as type='alev' with audience='Kids', so on type_code alone it would
  // read "All Levels" inside "Kids & Teens" — a parent won't recognise their
  // 14-year-old in that. The `alev:Kids` entry relabels it. The real fix is to
  // give the Teens class its OWN type_code in `classes`; until then this pair
  // carries the label. Do not remove this comment — the debt is still here.
  // Kids classes also carry min/max age. This is the ONE place the ranges live —
  // the trial card's age-range badge, the trial step-2 age filter, and the
  // next-class embed's "Ages x to y" all derive from these, so the numbers are never
  // written twice. Ranges confirmed by the academy: Mini 3-5, Kids BJJ 5-13,
  // Kids MMA 5-13, Teens 13-17. jun & jmma share a range on purpose — discipline
  // (grappling vs striking), not age, separates them.
  var COPY = {
    gi:   { grad:"g1", desc:"Classic Jiu-Jitsu in the gi. Grips, control and submissions with the uniform.", age:"" },
    nogi: { grad:"g3", desc:"Wrestling-style grappling. Shorts and a rash guard, no uniform needed.", age:"" },
    alev: { grad:"g2", desc:"Everyone trains together, from day one to black belt. Drills scale to you.", age:"" },
    beg:  { grad:"g1", desc:"New to it? Start here. Zero experience needed — everyone's in the same boat.", age:"" },
    adv:  { grad:"g7", desc:"Higher pace and finer detail for experienced grapplers.", age:"" },
    fund: { grad:"g2", desc:"The core positions, escapes and principles everything else is built on.", age:"" },
    mma:  { grad:"g4", desc:"Striking, takedowns and ground game combined. High energy, serious cardio.", age:"" },
    jmma: { grad:"g4", title:"Kids MMA", desc:"Striking and grappling for kids. Coordination, confidence, and a lot of energy burned.", min:5, max:13 },
    jun:  { grad:"g5", title:"Kids BJJ", desc:"Jiu-Jitsu for juniors. Confidence, discipline and real skills, the fun way.", min:5, max:13 },
    mini: { title:"Mini Champs", grad:"g6", desc:"First steps on the mats. Games, movement and a lot of laughing.", min:3, max:5 },
    omat: { grad:"g5", desc:"Open training. Roll, drill and put your own game together.", age:"" },
    // (type_code, audience)-specific — see the DISPLAY-LAYER PATCH note above.
    "alev:Kids": { grad:"g7", title:"Teens BJJ", desc:"Real training and real skills, with people their own age.", min:13, max:17 }
  };
  // Specific (type_code, audience) pair wins; plain type_code is the fallback.
  function copyFor(tc, aud){ return COPY[tc+":"+aud] || COPY[tc] || null; }
  // Age range of a class, from the COPY min/max (the single source); null when
  // the class has none (adult classes).
  function ageRangeFor(tc, aud){ var c=copyFor(tc,aud); return (c && c.min!=null && c.max!=null) ? {min:c.min, max:c.max} : null; }
  // The name a visitor sees: the COPY title when there is one, else the
  // timetable's type_label (trial.html's card rule).
  function titleFor(tc, aud, typeLabel){ var c=copyFor(tc,aud); return (c && c.title) ? c.title : typeLabel; }

  // ---- TRIAL-BOOKABLE type_code allow-list ----------------------------------
  // SOURCE OF TRUTH (confirmed with the academy): the classes in the app ARE
  // the truth for what a trial can book. The WordPress marketing site is out of
  // date and is NOT to be reconciled against — e.g. Neutral Bay genuinely has no
  // Beginners and no adult Striking, whatever the site still lists.
  //
  // The academy advertises these seven as trial entry points, so these are the
  // ONLY class types a first-timer may book (jmma = Kids MMA, a real entry point:
  // "Striking — Adults & Kids 6+"). Cards are still derived from the live timetable
  // (correct — move a class, the page follows), but two live types stay invisible:
  //   adv  — their own site gates it at "3 stripe white belt+"
  //   omat — unsupervised open training, not a first class
  // This is a UX affordance only — the trial-booking Edge Function enforces the
  // same set server-side (TRIAL_TYPE_CODES, its TWIN — see the header), because a
  // client-side list is not a control.
  var TRIAL_TYPES = { beg:1, alev:1, nogi:1, mma:1, jmma:1, jun:1, mini:1 };
  function isTrialType(tc){ return !!TRIAL_TYPES[tc]; }

  var DOW = ["Sunday","Monday","Tuesday","Wednesday","Thursday","Friday","Saturday"];
  var MON = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];

  // 'HH:MM[:SS]' -> minutes since midnight
  function hhmmToMin(t){ t=String(t||""); var p=t.split(":"); return (parseInt(p[0],10)||0)*60+(parseInt(p[1],10)||0); }

  // "Now" in Australia/Sydney -> { dateStr:'YYYY-MM-DD', minutes:Number }.
  // `at` (a Date) is for tests; omitted = the real now.
  function sydneyNow(at){
    var f = new Intl.DateTimeFormat("en-CA",{ timeZone:SYDNEY_TZ, year:"numeric", month:"2-digit", day:"2-digit", hour:"2-digit", minute:"2-digit", hour12:false });
    var o = {}; f.formatToParts(at || new Date()).forEach(function(p){ if(p.type!=="literal") o[p.type]=p.value; });
    var hh = (o.hour==="24") ? "00" : o.hour;   // some engines emit 24 at midnight
    return { dateStr:o.year+"-"+o.month+"-"+o.day, minutes:(parseInt(hh,10)||0)*60+(parseInt(o.minute,10)||0) };
  }
  // A 'YYYY-MM-DD' string + n days -> UTC Date (date arithmetic, tz-safe)
  function addDays(dateStr,n){ var d=new Date(dateStr+"T00:00:00Z"); d.setUTCDate(d.getUTCDate()+n); return d; }

  // ============================================================================
  // SLOT PROJECTION
  // Projects the weekly grid (public_timetable rows matching `match`) onto the
  // next `days` DAYS starting today in Australia/Sydney. Emits a slot on each date
  // whose weekday === the class's day_of_week and that is not past the class's last
  // day (ends_on, inclusive; null = no end — the same rule as the database's
  // _class_runs_on, 192), dropping any occurrence that is over:
  //   keepUntil "end"   (trial.html) — keep a class until it ENDS, not until 2h
  //                     before it starts: future classes show, a class in progress
  //                     still shows (John's "arrived a few minutes late" case), a
  //                     class that already ended drops. Missing/zero duration
  //                     falls back to 60 min so the row still behaves.
  //   keepUntil "start" (next-class embed) — drop it once it has started.
  // Applied to EVERY day (cross-midnight edge). Returns day groups (a day with no
  // slots is left out), slots sorted by start time:
  //   [{ label:"Monday 7 Dec", dateStr, dayOffset, slots:[{class_id,timeLabel,time,row}] }]
  // ============================================================================
  function projectSlots(rows, match, opts){
    opts = opts || {};
    var days = opts.days || 35;
    var untilStart = opts.keepUntil === "start";
    var syd = opts.now || sydneyNow();
    var matches = (rows || []).filter(match);
    var groups = [];
    for(var i=0;i<days;i++){
      var d = addDays(syd.dateStr,i);
      var dateStr = d.toISOString().slice(0,10);
      var dow = d.getUTCDay();
      var daySlots = matches.filter(function(r){ return r.day_of_week===dow && (!r.ends_on || dateStr <= String(r.ends_on).slice(0,10)); });
      daySlots = daySlots.filter(function(r){
        var durationMin = untilStart ? 0 : (Number(r.duration_minutes) || 60);
        return (i*1440 + hhmmToMin(r.start_time_raw) + durationMin) > syd.minutes;
      });
      if(!daySlots.length) continue;
      daySlots.sort(function(a,b){ return hhmmToMin(a.start_time_raw)-hhmmToMin(b.start_time_raw); });
      groups.push({
        label: DOW[dow]+" "+d.getUTCDate()+" "+MON[d.getUTCMonth()],
        dateStr: dateStr,
        dayOffset: i,
        slots: daySlots.map(function(r){
          return { class_id:r.class_id, timeLabel:r.start_time, time:String(r.start_time_raw||"").slice(0,5), row:r };
        })
      });
    }
    return groups;
  }

  // trial.html's step-3 slots: one (unit, type_code, audience), 35 days, kept until
  // the class ends.
  function trialSlots(rows, unitId, typeCode, audience, now){
    return projectSlots(rows, function(r){
      return r.unit_id===unitId && r.type_code===typeCode && r.audience===audience;
    }, { days:35, keepUntil:"end", now:now });
  }

  // The next-class embed: the earliest trial-bookable class for (unit, audience) in
  // the next 7 days that has not started yet. null when there is none.
  //   { class_id, type_code, audience, type_label, duration, dateStr, dayOffset,
  //     time:"HH:MM", title, ageRange }
  function nextTrialSlot(rows, unitId, audience, now){
    var g = projectSlots(rows, function(r){
      return r.unit_id===unitId && r.audience===audience && isTrialType(r.type_code);
    }, { days:7, keepUntil:"start", now:now });
    if(!g.length) return null;
    var s = g[0].slots[0], r = s.row;
    return {
      class_id: r.class_id, type_code: r.type_code, audience: r.audience, type_label: r.type_label,
      duration: Number(r.duration_minutes) || null,
      dateStr: g[0].dateStr, dayOffset: g[0].dayOffset, time: s.time,
      title: titleFor(r.type_code, r.audience, r.type_label),
      ageRange: ageRangeFor(r.type_code, r.audience)
    };
  }

  // "17:30" -> "5:30 PM"
  function time12(hhmm){
    var m = hhmmToMin(hhmm), h = Math.floor(m/60), mi = m%60;
    return ((h%12)||12) + ":" + (mi<10?"0":"") + mi + " " + (h<12?"AM":"PM");
  }
  // dayOffset 0 -> "Today", 1 -> "Tomorrow", else the weekday name.
  function dayWord(dateStr, dayOffset){
    if(dayOffset===0) return "Today";
    if(dayOffset===1) return "Tomorrow";
    return DOW[new Date(dateStr+"T00:00:00Z").getUTCDay()];
  }

  // ============================================================================
  // DEEP LINK — trial.html?unit=<legacy_id>&class=<type_code>&aud=<Adults|Kids>
  //             &at=<YYYY-MM-DDTHH:MM, Sydney local>
  // Pre-selection only, never trusted beyond it (the Edge Function re-validates).
  // Given the already-matched unit, returns:
  //   null                                    class/aud invalid -> the normal step 2
  //   { typeCode, audience, typeLabel, duration, slot:null }   class OK, no matching slot
  //   { ..., slot:{class_id,date,time,timeLabel,dayLabel} }    class and slot OK
  // The class must be trial-bookable AND run at that unit for that audience; the
  // slot must be one of trialSlots() for it (the same list step 3 shows). typeLabel
  // is the COPY title else type_label — exactly what the step-2 card would carry.
  // ============================================================================
  function resolveDeepLink(rows, unitId, cls, aud, at, now){
    cls = String(cls||"").trim().toLowerCase();
    aud = String(aud||"").trim();
    if(aud!=="Adults" && aud!=="Kids") return null;
    if(!isTrialType(cls)) return null;
    var hit = (rows||[]).filter(function(r){ return r.unit_id===unitId && r.type_code===cls && r.audience===aud; })[0];
    if(!hit) return null;
    var out = { typeCode:cls, audience:aud, typeLabel:titleFor(cls, aud, hit.type_label), duration:hit.duration_minutes, slot:null };
    var m = /^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2})$/.exec(String(at||"").trim());
    if(!m) return out;
    var groups = trialSlots(rows, unitId, cls, aud, now);
    for(var i=0;i<groups.length;i++){
      if(groups[i].dateStr!==m[1]) continue;
      for(var j=0;j<groups[i].slots.length;j++){
        var s = groups[i].slots[j];
        if(s.time===m[2]){
          out.slot = { class_id:s.class_id, date:groups[i].dateStr, time:s.time, timeLabel:s.timeLabel, dayLabel:groups[i].label };
          return out;
        }
      }
    }
    return out;
  }

  var API = {
    SYDNEY_TZ:SYDNEY_TZ, COPY:COPY, copyFor:copyFor, ageRangeFor:ageRangeFor, titleFor:titleFor,
    TRIAL_TYPES:TRIAL_TYPES, isTrialType:isTrialType, DOW:DOW, MON:MON,
    hhmmToMin:hhmmToMin, sydneyNow:sydneyNow, addDays:addDays,
    projectSlots:projectSlots, trialSlots:trialSlots, nextTrialSlot:nextTrialSlot,
    time12:time12, dayWord:dayWord, resolveDeepLink:resolveDeepLink
  };
  if(typeof module!=="undefined" && module.exports) module.exports = API;
  else root.MyBJJTrial = API;
})(this);
