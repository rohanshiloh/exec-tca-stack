/ beat.q: each process says, in its own tab, what it does and what it has just done.
/ One line when it loads, then one every 30 s. It only reads what each process already holds.
/ From CTRL, with the stack up:   \l beat.q        loads it into TP, RDB, HDB, CHAIN and TCA
/ In the FEED tab (it has no port, so load it by hand):   \l beat.q
/ Or from a shell:                q beat.q -push   same as CTRL, then exits
/ Change the interval with .beat.iv:0D00:00:10; undo with .beat.stop[].

/ ── who am I: by port, or, with no port, the feed or the CTRL tab ──────────
.beat.port:"j"$system"p";
.beat.me:$[.beat.port; ((5010+til 5)!`TP`RDB`HDB`CHAIN`TCA) .beat.port; `sessX in key `.; `FEED; `CTRL];
if[null .beat.me; .beat.me:`other];

/ ── helpers ─────────────────────────────────────────────────────────────
.beat.f:{reverse "," sv 3 cut reverse string `long$x};               / 1234567 -> "1,234,567"
.beat.kv:{", " sv {string[x]," ",.beat.f y}'[key x;value x]};        / "quote 12, trade 3"
.beat.secs:{string[`long$x]," s"};
.beat.mb:{.beat.f[1e-6*.Q.w[]`used]," MB in use"};
.beat.say:{-1 string[`second$.z.T]," ",string[.beat.me],": ",x;};
.beat.cnt:{x!{@[{count get x};x;0]} each x};                       / rows in each named table
.beat.iv:0D00:00:30; .beat.t0:.z.p; .beat.n:0;

/ ── what each one says on load ──────────────────────────────────────────
.beat.hello:`TP`RDB`HDB`CHAIN`TCA`FEED!(
  {"I am the order-flow tickerplant. The feed sends me quotes, prints, orders and executions; I write each message to ",(last "/" vs string .u.L)," and publish it to the RDB and the chained TP. At midnight I tell them the day is over."};
  {"I subscribe to the TP and hold today's ",(", " sv string tables`.)," in memory. At end of day I save them to the HDB on 5012 and start the new day empty."};
  {"I serve past days from log/sym. The RDB tells me to reload after it saves a day."};
  {"I subscribe to the TP and relay every message to the TCA, so a slow TCA query can never hold up the TP. I keep no log and no data."};
  {"I am the TCA engine. I subscribe to the chained TP, stamp each parent's arrival mid, score each fill, and look for algos or venues going wrong every 10 s."};
  {"I simulate the market and the broker: a 385-minute session, closing auction included, squeezed into ",string[`minute$dayLen]," of wall clock and repeated. I publish everything to the TP."});

/ ── what each one says every .beat.iv ───────────────────────────────────
.beat.TP:{[s] m:.u.i-.beat.was; .beat.was:.u.i;
  "last ",.beat.secs[s],": logged ",.beat.f[m]," messages (",.beat.f[m%s],"/s) and sent each one to its subscribers (",
  .beat.kv[count each .u.w],"). ",(last "/" vs string .u.L)," now holds ",.beat.f[.u.i]," messages, ",.beat.f[1e-6*hcount .u.L]," MB."};
.beat.RDB:{[s] c:.beat.cnt tables`.; d:0|c-.beat.was; .beat.was:c;
  "last ",.beat.secs[s],": received ",.beat.kv[d]," rows. I hold ",.beat.kv[c]," rows of today, ",.beat.mb[],"."};
.beat.HDB:{[s] d:@[get;`date;`date$()];
  $[count d; "I serve ",string[count d]," past days, ",string[first d]," to ",string[last d],".";
    "No past days on disk yet: the RDB saves the first one at midnight."]};
.beat.CHAIN:{[s] m:.beat.n; .beat.n:0;
  "last ",.beat.secs[s],": relayed ",.beat.f[m]," messages (",.beat.f[m%s],"/s) to my subscribers (",.beat.kv[count each .u.w],")."};
.beat.TCA:{[s] c:.beat.cnt `trade`execs`parent`algoOrd`alerts; d:0|c-.beat.was; .beat.was:c;
  "last ",.beat.secs[s],": took in ",.beat.f[d`trade]," prints and ",.beat.f[d`execs]," execution reports. Today so far: ",
  .beat.f[c`parent]," parents in ",.beat.f[c`algoOrd]," algo orders, ",.beat.f[exec count i from execs where execType="F"],
  " fills scored, ",.beat.f[c`alerts]," alerts."};
.beat.FEED:{[s] x:sessX[]; m:tidN-.beat.was; .beat.was:tidN;
  ph:$[x<aucX0; "continuous trading"; doneDay>=dayNo[]; "closed: the auction has struck"; "closing auction, ends at a random moment"];
  "day ",string[1+dayNo[]],", ",string[09:15+`long$x*385]," on the session clock: ",ph,". Last ",.beat.secs[s],": ",
  .beat.f[m]," prints to the tape; ",string[count active]," algo orders working."};

/ ── the timer: run the process's own .z.ts first, then ours ──────────────
.beat.tick:{if[.z.p<.beat.t0+.beat.iv; :()]; s:1e-9*"j"$.z.p-.beat.t0; .beat.t0:.z.p;
  .beat.say @[.beat .beat.me;s;{"beat: ",x}]};

.beat.start:{
  .beat.was:$[.beat.me=`TP; .u.i; .beat.me=`RDB; .beat.cnt tables`.; .beat.me=`TCA; .beat.cnt `trade`execs`parent`algoOrd`alerts;
    .beat.me=`FEED; tidN; 0];
  if[(.beat.me=`CHAIN) & not `upd0 in key `.beat; .beat.upd0:upd; `upd set {[t;x] .beat.n+:1; .beat.upd0[t;x]}];
  if[not `ts0 in key `.beat; .beat.ts0:@[get;`.z.ts;{{}}]; .beat.t:system"t";
    .z.ts:{.beat.ts0 x; .beat.tick[]}; if[0=.beat.t; system"t 1000"]];
  .beat.say .beat.hello[.beat.me][]," A line every ",.beat.secs[1e-9*"j"$.beat.iv],"."};

.beat.stop:{
  if[`ts0 in key `.beat; .z.ts:.beat.ts0; if[0=.beat.t; system"t 0"]; delete ts0 from `.beat];
  if[`upd0 in key `.beat; `upd set .beat.upd0; delete upd0 from `.beat];
  -1"beat: stopped";};

/ ── CTRL: load this file into each process over a handle ─────────────────
.beat.push:{
  f:(first system"pwd"),"/beat.q";
  {[f;p] h:@[hopen;(`$"::",string p;1000);0Ni];
    if[null h; :-1"beat: nothing on ",string p];
    r:@[h;"\\l ",f;{"failed: ",x}]; hclose h;
    -1"beat: loaded on ",string[p],$[10h=type r; " (",r,")"; ""];}[f] each 5010+til 5;
  if[`push in key .Q.opt .z.x; exit 0]};

$[.beat.me=`CTRL; .beat.push[]; .beat.me in key .beat.hello; .beat.start[]; -1"beat: nothing to report here"];
