/ exec-tca-stack : synthetic feed  (market data tape + order/execution flow)
/ usage:  q feed.q [:host]:5010
/ Publishes to the main tickerplant WITHOUT a time column — the TP stamps
/ `time` (timespan) on receipt, per the kdb-tick contract.

\l sym.q
TP:`$":",$[count .z.x; first .z.x; ":5010"];
h:neg hopen TP;                              / async handle to the tickerplant
pub:{h(`.u.upd;x;y)};                        / feeds call .u.upd on the TP; y = columns, no time

/ all top-level (no namespace): KDB-X does not fall back to root for reads
n:count uni;
mid:value refPx;                             / live mid per sym, aligned to uni
prevMid:mid;                                 / the mid one tick ago: resting orders fill on the move
fastD:n#0f; slowD:n#0f;                       / venue after-effects, two speeds (bps pools)
impD:n#0f;                                    / our own market impact, decaying (bps)
vol:0.00001+0.000004*til n;                   / per-step volatility per sym (~0.1-0.4 bps)
/ After each fill a venue moves the mid AGAINST the trader by these amounts (bps):
/ fast = within a second (someone was quicker), slow = over about a minute
/ (someone knew more). Centred over the lit venues, so that an algo's own later
/ fills are not helped or hurt by its own routing; the dark venues leak nothing.
toxF:venues!(-0.4 -0.4 -0.4 0.8 0.0 0.0);    / EDGX: damage inside the first second
toxS:venues!(-0.5 -0.5 0.45 0.05 0.0 0.0);   / BATS: damage that keeps arriving
alpha:1.5;                                    / the decision's signal: bps the price drifts the order's way, on average
impK:0.02; impDecay:0.85;                     / impact per 100 shares, and how fast it partly fades per tick
pool:`ARCA`NSDQ`BATS`EDGX`EDGX`BATS`MLIT`INTL; / default router mix (lit-heavy, some dark/house)
litPool:`ARCA`NSDQ`BATS`EDGX`EDGX`BATS;        / sweep the lit book only
darkPool:`MLIT`MLIT`INTL;                      / midpoint and house only
/ the five broker algos the wheel chooses between, and how each one behaves
/   pTrade   share of ticks it sends a child     sMin,sRange  child size, in lots
/   pPassive share of lit children that rest      route        which venue pool
/ VWAP and TWAP ignore pTrade and the size draw: they trade to a schedule (below).
/ POV ignores them too: it takes a fixed share of each tick's volume.
algoParams:([algo:`VWAP`TWAP`POV`ARRIVAL`DARK]
  pTrade:0.5 1.0 0.8 1.0 0.25; sMin:1 1 1 3 2; sRange:3 3 4 6 5;
  pPassive:0.45 0.45 0.3 0.0 0.0; route:`pool`pool`pool`lit`dark);
algoNames:exec algo from 0!algoParams;
lot:100; seq:0; nTick:0;                       / nTick counts timer ticks (100ms each)
nid:{seq+:1; `$x,string seq};                 / monotonic id with a prefix
rnd:{-1f+2f*x?1f};                            / x draws, uniform on (-1,1)
/ q's random seed is fixed, so a restarted feed would replay the same orders with
/ the same ids into a tickerplant log that already holds them. Seed from the clock.
system"S ",string 1+`int$.z.t;

/ ── the trading day ─────────────────────────────────────────────────────
/ A real tape is U-shaped: heavy at the open and the close, quiet at lunch, and
/ the price moves most when the most is trading. The feed compresses one session
/ into dayLen of wall-clock time and repeats it, so a two-hour run is two days.
/ uShape scales activity at session fraction x (0 = open, 1 = close): about 2.2x
/ at either end and 0.55x at midday, roughly the shape of a US equity day.
dayLen:0D01:00;
t0:.z.p;
sessX:{ ((`long$.z.p-t0) mod `long$dayLen)%`long$dayLen };
uShape:{ d:-1f+2*x; 0.55+1.65*d*d };          / not xexp: a negative base gives 0n
tapeVol:n#0f;                                  / shares the street printed this tick, per sym
eVol:{ x*19.5*lot*5.5%n };                     / what a sym prints in a tick, on average, at activity x
H:300;                                         / a VWAP order's horizon: 30s, inside the 60s expiry
capV:0.2;                                      / and it never takes more than 20% of a tick's volume
povRate:0.1;                                   / POV: at most 10% of what the street prints in its name

/ ── the closing auction ────────────────────────────────────────────────
/ The day ends in an auction, NSE-style (rules from 7 Dec 2026): continuous trading
/ stops, orders collect for ten minutes, and one price is struck that matches the
/ most shares. A 385-minute day (375 continuous + 10 auction) scaled to dayLen:
/   aucX0          continuous trading ends; the auction opens
/   + 60% of it    market-on-close entry ends (limit orders only after)
/   last 20%       the auction ends at a random moment in here, then uncrosses
/ Between the uncross and the next open nothing trades.
aucX0:375%385;
aucW:1-aucX0;
dayNo:{ (`long$.z.p-t0) div `long$dayLen };
drawEnd:{ aucX0+aucW*0.8+0.2*first 1?1f };     / where today's random close falls
endX:drawEnd[]; doneDay:-1; lastDay:0; aucRef:n#0n;
/ NSE's reference price is the VWAP of the last 15 minutes of continuous trading
/ (15:15-15:30); with no trade in that window, the day's last trade; with no trade
/ all day, the previous close. Every print, ours included, updates the last trade;
/ those in the window are also added up per name for the VWAP.
refX0:aucX0-15%385;
refN:n#0f; refV:n#0f; ltp:n#0n; prevCl:mid;
refAdd:{[ix;px;sz] @[`ltp;ix;:;px];
  if[sessX[]>=refX0; @[`refN;ix;+;px*sz]; @[`refV;ix;+;`float$sz]]};
/ an algo order taken off the book is reported as a CANCEL on ord for what is left,
/ so ord records each order's whole life (the CEP's onOrd reads only NEWs)
cxl:{[o] if[count o; k:count o;
  pub[`ord;(o`sym; o`parentOrderID; o`algoOrderID; o`algo; k#`; o`side; ?[null o`limitPx;"M";"L"];
            (o`qty)-o`filledQty; o`limitPx; ?[o[`algo]=`CLOSE;"7";"0"]; k#`; k#`CANCEL)]]};
isCont:{ sessX[]<aucX0 };
/ every print carries a TAQ-style sale condition and a trade id. TAQ's field can hold
/ up to four codes and CTA leaves a regular trade blank; this feed uses UTP's: one
/ code per print, @ for a regular trade, 6 for the closing auction's print. The trade id
/ starts from the clock in microseconds, so a restarted feed normally begins past the
/ old ids: one feed at a time, a clock not set back, under one id per microsecond.
tidN:(`long$.z.p) div 1000;
tids:{ r:tidN+til x; tidN::tidN+x; r };
dayVol:{ x*36000*eVol 1.1 }[1];                 / about what one name trades in a day

/ ── market data ─────────────────────────────────────────────────────────
/ Each fill adds its venue's toxicity (bps) to the two drift pools. Those pools
/ decay, so a pool of D bps must be released as D*(1-decay) per step — otherwise
/ the same displacement is re-applied every tick and the price runs away.
/ NOTE the `::` — inside a lambda a plain `x:` binds a LOCAL, so the clamp was
/ silently doing nothing. (`x*:` and `x[i]+:` DO amend the global; `x:` does not.)
/ Decay and clamp are folded into one global assignment each.
mdStep:{ prevMid::mid; u:uShape sessX[];
  fastD::(-12f)|12f&0.55*fastD;               / fast decays sub-second, then clamp
  slowD::(-12f)|12f&0.99*slowD;               / slow decays over ~7s, then clamp
  rev:impD*impDecay-1; impD+:rev;             / impact fades: the price gives some back
  drift:1e-4*(0.45*fastD)+(0.01*slowD)+rev;   / per-step share of the move
  pull:0.0005*(value refPx)-mid;              / gentle pull to the anchor px
  mid+:pull+(mid*vol*(sqrt u)*rnd n)+(mid*drift); };   / variance scales with activity

pushQuotes:{ nv:count lit; r:n*nv;
  sy:raze nv#'uni; vv:r#lit; m:raze nv#'mid;  / sym-major rows, lit cycled within each sym
  hs:0.01*1+r?3; vj:0.005*rnd r;              / 1–3c half-spread, small per-venue offset
  pub[`quote;(sy; vv; m-hs+vj; m+hs+vj; lot*1+r?15; lot*1+r?15)]; };

pushTape:{ if[not isCont[]; tapeVol::n#0f; :()];   / no continuous prints in the auction
  k:1|floor (10+rand 20)*uShape sessX[]; ix:k?n;   / 10–29 prints a tick, shaped by the day
  sz:lot*1+k?10; tapeVol::@[n#0f; ix; +; `float$sz];          / the VWAP clock reads this
  px:(mid ix)+0.005*rnd k; refAdd[ix;px;sz];
  pub[`trade;(uni ix; pool k?count pool; px; sz; k#`$"@"; tids k)]; };

/ ── order / execution flow ──────────────────────────────────────────────
/ parent (the PM's order) -> algo orders (one per broker algo) -> children -> fills.
/ The feed works ALGO orders; a parent is just the sum of its algo orders.
/ limitPx is null for a market order; born is the tick it arrived on.
active:([algoOrderID:`symbol$()] parentOrderID:`symbol$(); sym:`symbol$(); side:`char$();
  algo:`symbol$(); qty:`long$(); filledQty:`long$(); limitPx:`float$(); born:`long$();
  wTot:`float$(); wCum:`float$());              / VWAP schedule: volume expected / volume seen so far

spawnParent:{ u:uShape sessX[]; x:sessX[];
  / Target Close: from the last 10% of the continuous day until market-on-close
  / entry ends, some parents go straight into the auction as market-on-close.
  if[(x>=0.9*aucX0) & x<aucX0+0.6*aucW; if[0.02>first 1?1f; spawnClose[]]];
  if[not isCont[]; :()];
  if[(0.08*u)<first 1?1f; :()];               / ~9% of ticks start a parent: more at the open and close
  s:first 1?n; sd:$[0.5>first 1?1f;"B";"S"]; sg:$[sd="B";1f;-1f];
  q:lot*10*1+first 1?40; p:nid"P";
  / 30% of parents carry a limit 1-3 bps through the arrival mid; the rest are market
  isLim:0.3>first 1?1f; ot:$[isLim;"L";"M"];
  lim:$[isLim; (mid s)*1+1e-4*sg*1+first 1?2f; 0n];
  / a parent carries a small directional signal: the price tends to drift its way
  / over the next half minute. That is decision quality, separate from execution.
  @[`slowD; s; +; sg*alpha*first 1?2f];
  / the parent, as the OMS records it: no algo yet, no child
  pub[`ord;(enlist uni s; enlist p; enlist `; enlist `; enlist `; enlist sd; enlist ot;
            enlist q; enlist lim; enlist "0"; enlist `; enlist `NEW)];
  / the trader hands it to one or two DIFFERENT broker algos, picked at random.
  / Random assignment reduces selection bias and gives each algo a comparable
  / sample of flow; enough of it is what makes the comparison meaningful.
  q1:lot*floor 0.6*q%lot;                      / a 60/40 split, in whole lots
  qs:$[0.6>first 1?1f; enlist q; (q1; q-q1)];
  k:count qs; ids:nid'[k#"A"]; al:algoNames neg[k]?count algoNames;   / neg: deal, no repeats
  `active upsert ([] algoOrderID:ids; parentOrderID:k#p; sym:k#uni s; side:k#sd; algo:al;
    qty:qs; filledQty:k#0; limitPx:k#lim; born:k#nTick; wTot:?[al=`TWAP; k#`float$H; k#H*eVol u]; wCum:k#0f);
  pub[`ord;(k#uni s; k#p; ids; al; k#`; k#sd; k#ot; qs; k#lim; k#"0"; k#`SOR; k#`NEW)]; };

workOrders:{ if[(0=count active) | not isCont[]; :()];
  / the schedule clocks: VWAP counts the street's volume in its name as it prints,
  / TWAP counts ticks. Same schedule, different clock.
  update wCum:wCum+?[algo=`VWAP; tapeVol uni?sym; 1f] from `active where algo in `VWAP`TWAP;
  a:select from (0!active) where algo<>`CLOSE;    / Target Close waits for the auction
  / a limited order only trades while the touch is inside its limit
  m0:mid uni?a`sym; isBuy:(a`side)="B";
  a:a where (null a`limitPx) | ?[isBuy; (m0+0.01)<=a`limitPx; (m0-0.01)>=a`limitPx];
  a:a lj algoParams;                            / each algo order picks up its algo's behaviour
  / VWAP trades to a schedule. By now it should have done qty x (volume seen so far
  / / volume expected over its horizon); it trades only when it is behind that line.
  / This is an ADAPTIVE VWAP: the schedule follows the volume that actually prints,
  / so it speeds up when the street does. A classic VWAP fixes its slices in advance
  / from a historical volume curve. TWAP is the same machine on a clock: qty x
  / (ticks so far / H), blind to volume. POV has no schedule at all: every tick it
  / takes up to povRate of what the street printed in its name, never more.
  isV:a[`algo] in `VWAP`TWAP; isP:a[`algo]=`POV;
  behind:(`long$a[`qty]*1f&a[`wCum]%a`wTot)-a`filledQty;
  pv:lot*floor povRate*tapeVol[uni?a`sym]%lot;  / POV's allowance this tick, whole lots
  pt:?[isV; `float$behind>=lot; ?[isP; `float$pv>=lot; a`pTrade]];
  w:where (count[a]?1f)<1f&pt;                  / each order trades only on its share of ticks
  a:a w; isV:isV w; isP:isP w; behind:behind w; pv:pv w;
  if[0=count a; :()];
  c:count a; si:uni?a`sym; sg:?[(a`side)="B"; 1f; -1f]; r:a`route;
  vn:?[r=`lit; litPool c?count litPool; ?[r=`dark; darkPool c?count darkPool; pool c?count pool]];
  / a VWAP or TWAP order more than 10% of its size behind schedule stops resting and crosses
  late:isV & behind>0.1*a`qty;
  passive:(vn in lit) & ((c?1f)<a`pPassive) & not late;
  / VWAP sizes its child to the gap, capped at capV of the tick's volume; TWAP to the
  / gap alone, so at midday it takes a bigger share of a thinner tape; POV takes its
  / allowance; the rest draw a size
  vw:lot*floor ((`float$behind) & ?[a[`algo]=`TWAP; 0w; capV*tapeVol si])%lot;
  slice:(a[`qty]-a`filledQty) & ?[isV; vw; ?[isP; pv; lot*a[`sMin]+floor a[`sRange]*c?1f]];   / capped at remaining
  / A resting order fills mainly when the market comes to it: here a resting buy is
  / hit as the price falls or holds, never as it rises. That makes adverse selection
  / possible, where filling every resting order by construction would hide it; the
  / rebate is what a venue pays you to accept it. (Real queues also fill through
  / queue advance and contra flow; this feed keeps only the price-driven part.)
  k:where (slice>0) & not passive & 0<sg*(mid si)-prevMid si;
  if[0=count k; :()];
  a:a k; vn:vn k; passive:passive k; si:si k; sg:sg k; c:count k; slice:slice k;
  takePx:(mid si)+0.01*sg;                      / take: pay the far touch
  makePx:(prevMid si)-0.01*sg;                  / make: the near touch you were resting on
  px:?[passive; makePx; ?[vn in lit; takePx; mid si]];   / dark / house fill at the mid
  liq:?[vn in lit; ?[passive; "A"; "R"]; ?[vn=house; "I"; "M"]];
  / R removed lit, A added lit, I internalised, M dark midpoint.
  / functional amend: accumulates when two orders hit the same sym in one tick
  @[`fastD; si; +; neg sg*toxF vn];             / the venue's after-effect, against the trader
  @[`slowD; si; +; neg sg*toxS vn];
  / our own impact: moves the price now, then partly fades. The same child costs more
  / at midday, when fewer shares trade against it, and less at the open and close.
  imp:sg*impK*(slice%lot)%uShape sessX[];
  @[`impD; si; +; imp]; @[`mid; si; *; 1+1e-4*imp];
  cum:a[`filledQty]+slice; lv:a[`qty]-cum;      / per algo order, mirroring FIX CumQty / LeavesQty
  pub[`execs;(a`sym; a`parentOrderID; a`algoOrderID; a`algo; nid'[c#"C"]; a`side; c#"F";
             px; slice; lv; cum; vn; liq)];
  pub[`trade;(a`sym; vn; px; slice; c#`$"@"; tids c)];   / our own fills print on the tape too
  refAdd[si;px;slice];
  `active upsert (cols active)#update filledQty:cum from a;   / write progress back by key
  if[count fin:a[`algoOrderID] where lv<=0; delete from `active where algoOrderID in fin]; };

/ A Target Close parent: one CLOSE algo order for the whole size, sent as a
/ market-on-close order. The broker holds it (it may arrive before the auction
/ opens) and it does nothing until the uncross, where it fills at the closing
/ price (or partly, if its side of the book is the heavy one).
spawnClose:{ s:first 1?n; sd:$[0.5>first 1?1f;"B";"S"];
  q:lot*10*1+first 1?40; p:nid"P"; id:nid"A";
  pub[`ord;(enlist uni s; enlist p; enlist `; enlist `; enlist `; enlist sd; enlist "M";
            enlist q; enlist 0n; enlist "0"; enlist `; enlist `NEW)];
  `active upsert ([] algoOrderID:enlist id; parentOrderID:enlist p; sym:enlist uni s; side:enlist sd;
    algo:enlist `CLOSE; qty:enlist q; filledQty:enlist 0; limitPx:enlist 0n; born:enlist nTick;
    wTot:enlist 0f; wCum:enlist 0f);
  pub[`ord;(enlist uni s; enlist p; enlist id; enlist `CLOSE; enlist `; enlist sd; enlist "M";
            enlist q; enlist 0n; enlist "7"; enlist `AUCT; enlist `NEW)];   / tif 7 = at the close (FIX) };

/ Strike one price for one name. The street's book is drawn here, at the uncross:
/ market-on-close buys mb and sells ms, and limit-on-close orders a few bps either
/ side of the reference price. At each candidate price p, demand is every buy that
/ would pay p or more, supply every sell that would take p or less; the close is
/ the p where the matched volume (the smaller of the two) is largest, then where
/ the leftover imbalance is smallest, then the one nearest the reference.
strike:{[mb;ms;bp;bq;sp;sq;ref]
  P:asc distinct bp,sp;
  D:mb+{sum y where x>=z}[bp;bq] each P;
  S:ms+{sum y where x<=z}[sp;sq] each P;
  v:D&S; im:abs D-S;
  c:where v=max v; c:c where im[c]=min im c; c:c where (abs P[c]-ref)=min abs P[c]-ref;
  i:first c; (P i; v i; (D i)-S i) };

uncross:{ c:select from active where algo=`CLOSE;
  m:40; B:0.08*dayVol;                            / the auction is about 8% of the day
  i:0; while[i<n;
    s:uni i; ref:$[null aucRef i; mid i; aucRef i];
    o:0!select from c where sym=s;
    ob:sum o[`qty] where o[`side]="B"; os:sum o[`qty] where o[`side]="S";
    mb:ob+lot*floor (B*0.2+0.25*first 1?1f)%lot;  ms:os+lot*floor (B*0.2+0.25*first 1?1f)%lot;
    bp:ref*1+1e-4*-25+30*m?1f; sp:ref*1+1e-4*-5+30*m?1f;     / limits: buys mostly below, sells above
    bq:lot*floor (B*0.6%m)*(0.5+m?1f)%lot; sq:lot*floor (B*0.6%m)*(0.5+m?1f)%lot;
    r:strike[mb;ms;bp;bq;sp;sq;ref]; cp:0.0001*floor 0.5+1e4*r 0; vol:r 1;
    if[vol>0; pub[`trade;(enlist s; enlist `AUCT; enlist cp; enlist vol; enlist `$"6"; tids 1)]];   / the closing print
    / market-on-close goes first; if one side's MOC alone exceeds what matched, it is pro-rated
    if[count o;
      fb:1f&vol%mb; fs:1f&vol%ms;
      fq:lot*floor (o`qty)*?[o[`side]="B"; fb; fs]%lot;
      k:where fq>0;
      if[count k; o:o k; fq:fq k; ck:count k;
        pub[`execs;(o`sym; o`parentOrderID; o`algoOrderID; o`algo; nid'[ck#"C"]; o`side; ck#"F";
                   ck#cp; fq; (o`qty)-fq; fq; ck#`AUCT; ck#"C")];   / already inside the one auction print
        `active upsert (cols active)#update filledQty:fq from o]];
    mid[i]:cp; i+:1];
  prevMid::mid; impD::n#0f; refN::n#0f; refV::n#0f; ltp::n#0n; prevCl::mid;
  cxl 0!select from active where algo=`CLOSE, filledQty<qty;   / what did not fill is cancelled at the close
  delete from `active where algo=`CLOSE; };

/ Run each tick: note the reference price when the auction opens, uncross at the
/ random end, and draw tomorrow's random end.
closeStep:{ d:dayNo[]; x:sessX[];
  / a new day whose predecessor never uncrossed (the machine slept through it):
  / cancel the stranded market-on-close orders and forget that day's reference
  if[d>lastDay; if[doneDay<lastDay; cxl 0!select from active where algo=`CLOSE;
      delete from `active where algo=`CLOSE;
      aucRef::n#0n; refN::n#0f; refV::n#0f; ltp::n#0n; endX::drawEnd[]]; lastDay::d];
  if[d<=doneDay; :()];
  if[(x>=aucX0) & null first aucRef; aucRef::?[refV>0; refN%refV; ?[null ltp; prevCl; ltp]]];
  if[x>=endX; uncross[]; doneDay::d; aucRef::n#0n; endX::drawEnd[]] };

/ an algo order that has not finished within 60s is abandoned: its unfilled
/ remainder is what the opportunity-cost benchmark measures.
expire:{ o:0!select from active where born<nTick-600, algo<>`CLOSE;
  cxl o; delete from `active where algoOrderID in o`algoOrderID; };

.z.ts:{ nTick+:1; mdStep[]; pushQuotes[]; pushTape[]; spawnParent[]; workOrders[]; closeStep[]; expire[] };
system"t 100";                                 / drive the feed every 100ms
-1"feed → ",string[TP]," : ",string[n]," names, t=100ms. \\t 0 to pause.";
