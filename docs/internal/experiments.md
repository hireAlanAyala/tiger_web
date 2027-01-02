# Every experiment, and what it said

Look here before you try something, so that nothing that failed is tried twice. Each line links to its full write-up. **When an experiment ends, add its line here, whatever the result.**

Speeds are requests a second on rented machines, all in 2026. "Rough" was measured on a busy desktop: it shows a direction, and says nothing about a server. µs is a millionth of a second.

## Speed: how the server and Node wait for each other

Both look at shared memory without a rest: the fastest way known on two processors, but it burns a processor when traffic is light.

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Give the processor up after an empty look, on one processor (28 Dec) | 790 to 19,100 requests a second (rough) | Built | See the next line | [one-core](../plans/one-core.md) |
| One processor: sleep at once (31 Dec) | Alone 11,056 pages against 12,066. Beside a backup 6,398 against 3,790, and saves 3,187 against 1,043 | Open | Listed below | [one-core](../plans/one-core.md) |
| Two processors: always sleep (29 and 31 Dec) | Saves -34%. With a proxy on the same processors: +32 to 46% on 29 Dec, pages +12% on 31 Dec | No | A server shares its processors | [one-core](../plans/one-core.md); private notes, `cores` |
| Two processors: look 100 or 200 µs, then sleep (31 Dec) | About 2% fewer pages, not explained; saves the same. Beside a proxy more pages, but 13 to 22% fewer saves. At 100 requests a second Node takes 0.05 of a processor, not 0.97 | No: no loss is accepted | The 2% is explained | private notes, `cores` |
| A rule that chooses by itself (29 Dec) | Closes 24 to 37% of the gap to Fastify behind a proxy, loses about 5% without one | No | A sign that tells the two cases apart | [one-core](../plans/one-core.md) |
| Look; when looks fail, stop looking for a while (31 Dec) | In model programs within 7% of the best in 16 of 18 cases; 1,090 against 9,990 when held beside a busy program | Open, never in Kissly | Two processors are taken up again | private notes, `cores` |
| Other ways to wake (21 Apr, 31 Dec) | Futex wait in the server's ring: 28,000, looking 45,000 (rough). Futex, eventfd, epoll and io_uring lie within 1.5 µs; any wake costs 7.5 to 42 | No: chosen by fit, not speed | Not written down | [todo](../plans/todo.md); private notes, `cores` |
| More Node processes for pages (5 and 31 Dec) | One: 21,660 pages. Two: 15,940. On a desktop two to four gained nothing (rough) | No | More than two processors, once Node is the limit | [concurrency-findings](concurrency-findings.md); private notes, `cores` |
| Worker processes that look less often when idle (28 Dec) | Every ms cost 7.6% of reads, every 5 ms nothing. A rare worker starts after 2.8 ms, not 0.6 | Built | - | [concurrency-findings](concurrency-findings.md) |

## Speed: the network, and requests in flight

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Where a small page's time goes (31 Dec) | 58% of the server's processor is Linux's network work, 37% our code. Plain Node pays the same | Normal, no fault | A profile with far more than 2.5 interrupts a page | [network-cost](network-cost.md) |
| One database lock for all the reads of a tick (30 and 31 Dec) | Pages +22%, mix +18%, saves +5%. Another program's checkpoint must now wait, or mostly fails | Built | - | [decision-reads-hold](decision-reads-hold.md) |
| Answers that are ready together leave together (31 Dec) | Pages +22% (21,538 to 26,287), mix +17%, saves +12%. The same calls made at the end of the look: +18% | Built | - | [decision-answers-together](decision-answers-together.md) |
| 8 requests in flight in place of 4 (31 Dec) | On top of that: pages +7% (26,287 to 28,221), mix +8%, saves the same (2, 4, 8 and 16 in flight within 2%). Without answers together, on 5 Dec: nothing | Built | - | [decision-runtime-topology](decision-runtime-topology.md) |
| 16 or 32 in flight (31 Dec) | 16: among nine pages to a save, 26,258 pages against 25,768 with 8, and a save waits 15 ms, not 2. A prototype earlier, pages alone: 31,233 and 35,291 | No | Saves no longer stand behind pages | [decision-runtime-topology](decision-runtime-topology.md); private notes, `cores` |
| Interrupts put off 0.2 ms, a Linux setting (31 Dec) | Pages +10% on top of answers together. A lone visitor waits 0.22 ms, not 0.15 | Open: the owner's choice | The owner takes the trade | private notes, `cores` |
| Other options of the ring (31 Dec) | Fewer empty calls, deferred or cooperative work: nothing. A kernel polling thread: 70,950, not 83,873, in a bare program | No | A newer Linux: 6.8 refused a receive that stays armed | private notes, `cores` |
| Many requests in one call to Node (May and 31 Dec) | 2.6 times the speed was projected, never built. Node finds just one call ready in 96% of its looks: nothing to group | No | Several calls wait for Node at once | [decision-runtime-topology](decision-runtime-topology.md); private notes, `cores` |
| A crowd behind a proxy (29 Dec) | As it is, 5,881. Our limit of 128 connections raised to 1,024: 17,032. The proxy held to 100: 26,738 | Hold the proxy to 100; 128 stays | A site where that is not enough | private notes, `network-load` |
| Beside Fastify and Express, two processors (28 and 29 Dec) | Nine pages to a save: 31,500, theirs 32,800 and 25,200. Saves: 17,600, theirs 13,500 and 10,900. With a proxy on the same processors: 4,530, Fastify 6,820 | Level with Fastify, not faster | After any large change in speed | [mvp-2](../plans/mvp-2.md); [one-core](../plans/one-core.md) |

## Speed: work inside the server and Node

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Fewer trips to Node for a request (Apr) | Four trips: 15,000. One trip: over 60,000. Reading the call in native code first: 14% slower (all rough) | One trip built | JavaScript values from native code get much cheaper | [decision-shm-1rt-protocol](decision-shm-1rt-protocol.md) |
| Settings and buffers (Mar and Apr) | Tick of 1 ms, larger SQLite cache, mapped file: nothing. Our own log off: +3%, kept on. SQLite's `NORMAL`: +21%. Send buffers of 64 KB, not 256: +38%; 32 KB gives 9% more and holds half the list (all rough) | `NORMAL` and 64 KB built | The data is far larger than memory | [load-findings](load-findings.md); [decision-send-buffer-size](decision-send-buffer-size.md) |
| Waste in each request (Mar to Dec) | Prepared SQL kept: reads +43% (rough), accepted orders 5,054 to 11,082. 400 KB written for nothing: two fifths of throughput (rough). A slow search of each page: 16 KB pages 47% faster | Built; a comparison guards it | - | [request-cost-findings](request-cost-findings.md); [decision-slot-buffers](decision-slot-buffers.md); [measuring](../plans/measuring.md) |
| The checksum on the bridge between server and Node (30 Dec) | Page of 15 products: 21,500 as it is, 24,200 with a faster checksum, 25,600 with none | Gone (protocol 32) | A wrong value saved that a native library's stray write explains | [sidecar-core](../plans/sidecar-core.md); private notes, `bridge-cost` |
| TypeScript on the shared core (30 and 31 Dec) | First try: a small answer handed over 2.7 times slower. Mended: pages 35,467, before 35,613, inside the noise | Built | - | [sidecar-core](../plans/sidecar-core.md); private notes, `sidecar-core` |
| Uploads through the server (26 Dec) | Eight at 1 Gbit/s with SHA-256 cost 53% of pages. With Aegis and a limit per tick, 3 to 9% | No: real sites use a bucket | Files kept on the server's own disk are wanted | [decision-pack](decision-pack.md) |
| Files sent straight to a bucket (26 Dec) | Every signed limit held. But in 8 of 56 cut uploads it said "not there", and the file was there 1.5 s later | Built: "cannot tell" is an answer | Another provider | [bucket trial](decision-pack.md) |
| 1,000 watchers of one live page (29 Dec) | The last one waits 10 s. Two faults mended: 0.1 to 0.2 s. Drawn once for all: 0.01 s (all rough) | Open: nothing built | The first outside person has been, or somebody meets the limit of 64 | [live-1000](../plans/live-1000.md) |
| A faster compile for a new action (29 Dec) | About 10 s. Flags, linker, fewer copies: nothing. The compiler's own code generator: 2.6 s, and a server that answers wrongly. A slow scan mended: 5.9 to 1.2 s at 902 actions (all rough) | Scan built, the rest no | The newer Zig, or a server that takes the project as tables | [decision-project-compile](decision-project-compile.md); private notes, `compile` |

## Safety of saves

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Several saves at once (4 Dec) | Of 2,000 transfers answered "done" 500 counted. One at a time: all count, and 41,000 a second became 30,000 (rough) | Built: one at a time | - | [decision-mutation-turn](decision-mutation-turn.md) |
| A mark in every save, to match log and database (Dec) | -20 to -27% of saves (rough) | No. Written only when a worker is involved | Workers kept as rows, which would replace it | [decision-wal-dispatch-crash](decision-wal-dispatch-crash.md); [todo](../plans/todo.md) |
| Answer "saved" only once it is on the disk (28 Dec) | Waiting in SQLite: 180 saves a second against 10,000. Holding the answers: 4,200, pages unharmed (all rough) | Open: put off | A business or payments rest on it, or a save is reported lost | [when-a-save-is-saved](../plans/when-a-save-is-saved.md) |
| Change an answer while it crosses to the server (30 Dec) | The checksum refused 1,000 of 1,000 (gone since protocol 32). A Zig handler given up on still saved a wrong value in 10 of 5,000; with private memory and one copy, 0 | Built, in the core | - | [adapter-kit](../plans/adapter-kit.md); private notes, `bridge-hole` |
| Clients that stop halfway (26 Dec) | 128 idle ones shut everybody out for 110 s; now a new visitor is served in 0.02 s | Built | - | [send-stall-findings](send-stall-findings.md) |
| New machines, guide followed word for word (27 and 28 Dec) | The day before, the guide's deployment lost 150 of 150 saves. Mended: none lost by kills, a reboot or a full disk. A power cut lost the last second | Round 1 done | Round 2, below | [fresh-machines](../plans/fresh-machines.md) |

## Tools that find mistakes

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Random requests that act more like people (28 Dec) | Of 16 planted mistakes 5 found, today 4, but by most seeds and not by luck | Accepted | Listed below | [random-requests](../plans/random-requests.md) |
| A crawl that presses buttons (29 Dec) | 0 of 16 planted mistakes, random requests 4. A press costs about five requests | No | Faults lie in the pages, or a press costs what a request does | [decision-rejected-checks](decision-rejected-checks.md) |
| `kissly repl`, for an agent (29 Dec) | Faults proved with it 12 and 18, without it 15 and 21. Both mended seven of seven | Paused after its first part | The owner has used it and wants more | [decision-repl-paused](decision-repl-paused.md); [repl-trial](../plans/repl-trial.md) |
| `kissly touches`: what uses a column; and marked copies (29 to 31 Dec) | `grep` alone found 8 of 8 mistakes. Marking text that must stay alike would have caught 0 of 11 | No; `reads` lines in `audit.txt` instead | An application too large for `grep` | [decision-rejected-checks](decision-rejected-checks.md) |
| Name every place that lacks a new state (29 Dec) | 38 places named for 1 mistake | No; a rule in the guide | The narrow form, 5 places for 1, meets a second case | [decision-rejected-checks](decision-rejected-checks.md) |
| A list of where actions meet, for readers (28 Dec) | With it 4, 4 and 2 of 8 faults; without 1, 2 and 3 | No: not shown to help | Before a change, not after | [mvp-2](../plans/mvp-2.md) |
| Fail `check` for a status no test reached (31 Dec) | Could have named 1 of 22 mistakes at most | No | Real mistakes found behind such a status | [decision-rejected-checks](decision-rejected-checks.md) |
| Leave each condition out and see if a test notices (28 Dec) | Would name 12 of 36 faults, 6 testable today, in 139 lines | Open: the cheapest part only | Its turn comes, after the gaps | [roadmap](../plans/roadmap.md) |
| Test pages without a browser (26 Dec) | 0 of 96 requests differed from Chromium's; 6 to 11 ms a page (rough) | Built | A page passes there and fails in a browser | [page-tests](../plans/page-tests.md) |
| Run a worker's own code in `check` (29 Dec) | Of seven planted mistakes 2 fail and 5 show as a changed line | Partly built | The owner settles the words for the rest | [worker-code-tests](../plans/worker-code-tests.md) |

## What a developer writes

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| Three hard pages: table, board, drawing (27 Dec) | No new primitive needed; 4 to 17 ms from hand to screen (rough). Hard was only work whose save is on its way | Kept as it is | A newcomer finds a page awkward | [client-heavy-pages](client-heavy-pages.md) |
| The browser sends a page's saves one at a time (27 Dec) | Six quick moves took 3.7 s, not 0.6 (rough). Without it, 0 of 72 runs showed unsaved work as saved | No | Not written down | [decision-order-and-repeats](decision-order-and-repeats.md) |

## How we work

| Tried | Result | Verdict | Try again when | Write-up |
|---|---|---|---|---|
| The booking application, built twice (28 Dec) | Effort spent on Kissly 23.2% and 20.9% (two readers), then 16.3% and 14.7%; the aim is under 10%. All 76 planted faults that broke a tested rule were noticed | Go on | Experiment 2, below | [decision-grading-tools](decision-grading-tools.md); [gap-loop](gap-loop.md) |
| Attack, mend, attack again (28 Dec) | 10, 10, 9, then 6 faults found. Mending made 3 of the second ten and 6 of the nine | When mending makes the faults, write that part again whole | Each new application | [decision-grading-tools](decision-grading-tools.md) |
| A year of changes to it (28 Dec) | Four requests passed every hidden test; no old booking lost | Parked at request 5 | The owner takes it up | [decision-grading-tools](decision-grading-tools.md) |
| A second agent only for tests (28 Dec) | A changed rule: one gap closed, 38% more tokens. A large feature: 4 faults, 3 without it | Not standard | Two or three more runs of both ways | [specialist-agents](../plans/specialist-agents.md) |
| Four readers, one for each part (28 Dec) | Under four minutes. Six rules they called untested were broken, and all 127 tests passed. They named 2 of the next attack's 8 finds | A step of the level Serious | - | [mvp-2](../plans/mvp-2.md) |
| The studio's booking site, built on Kissly and on Next.js from one brief (31 Dec) | Of 76 hidden scenarios 72 and 73 held, twice each. Rules broken: 2 and 1. 334,000 output tokens against 265,000. One build each: chance | Level. No attacker and no speed run yet | Built from scratch, twice on each side, once a sign-out ends the sign-in | [todo](../plans/todo.md), "Case studies" |

## What to try next

First what the first outside person needs, then speed, then the rest.

1. **One processor: look once, then sleep only when another program wants it**: one round, from 4 January. Built if at most 2% slower alone and nearly as fast as sleeping beside a busy program. Otherwise: sleep, and stop there ([one-core](../plans/one-core.md)).
2. **The speed without the bridge's checksum, measured again on the shared core**: 19% more on a page of 15 products was measured before it ([sidecar-core](../plans/sidecar-core.md)).
3. **New machines, round 2**: no finding may stop, lose or mislead ([fresh-machines](../plans/fresh-machines.md)).
4. **Experiment 2, a new application from the guide alone**: the rehearsal for the first person. Is Kissly under 10% of the effort? ([roadmap](../plans/roadmap.md)).
5. **A save's call before the pages waiting at Node**: among pages a save holds its turn 194 µs, among saves 59. A design first; it decides whether 16 or 32 in flight can be used (private notes, `cores`).
6. **What Node costs a page**: at most 30 µs, and the next limit. A new profile decides between less work and a second process (private notes, `cores`).
7. **Four processors**: nothing known. One build on two and on four (private notes, `cores`).
8. **Random requests that act more like people**: before experiment 3. The mistakes kept aside decide ([random-requests](../plans/random-requests.md)).
9. **The agent for tests, again**: two or three runs each way. It wins if fewer planted faults go unnoticed for fewer tokens of the main agent ([specialist-agents](../plans/specialist-agents.md)).
10. **Live pages for 1,000**: after the first person. The last watcher within 0.2 s, and other saves as fast as with none ([live-1000](../plans/live-1000.md)).

13. **A passkey sign-in and "Sign in with Google", built as plugins with nothing changed in Kissly** (owner, 2026-12-31), after 4 January. Kissly only remembers who somebody is; how they prove it is the application's, and that is the part that changes with the years. Passkeys are the hard case, never tried here: a question from the server, the browser's own answer, a signature to check. It passes if it is ordinary actions, a table and `signIn`, and `check` can test it. If it needs a hook, or data passed unseen with every action, the interface is wrong, and we know before outsiders use it ([cookie-findings](cookie-findings.md)).
    **Its other half: "Sign in with Google"**, which most applications want sooner. The way through, read in the code and not tried: Google sends the person back with a link, and a link may sign nobody in; so the page opens, a worker asks Google, the page is drawn again, and one last call signs in. It passes if a person waits no more than about two seconds longer than Google takes, a forged or repeated answer signs nobody in, and nobody is signed in to another person's account by a link they were sent. Then it is a plugin, so that no application works it out again. Written down with it: ending one sign-in when the service says so. Left until somebody needs them: a login posted back through the browser (SAML), which the check against other sites refuses; and a service that keeps the whole session itself, which is not to be fitted.

## Refused without trying

- SQLite locked for the server alone: no backup beside a running server ([decision-reads-hold](decision-reads-hold.md)).
- Live updates by row, not by table: little to gain, and a mistake shows old data ([live-1000](../plans/live-1000.md)).
- A limit by address in the server: behind a proxy everybody has one address ([send-stall-findings](send-stall-findings.md)).
- Input limits in comments: a language inside comments, and it finds few real mistakes ([decision-new-primitives](decision-new-primitives.md)).
- An action that runs because a row is ready: the hard part, the query, stays ([decision-new-primitives](decision-new-primitives.md)).
- Refusing or marking a second press: whether it is wrong is the application's to say ([decision-order-and-repeats](decision-order-and-repeats.md)).
- Test steps written as code: `check` cannot send, shorten or read them ([decision-new-primitives](decision-new-primitives.md)).
- Objects in place of SQL, `.tiger` files, rules copied to the browser, React as a renderer: they hide what happens, or keep a second copy of the truth ([ideas-kept-and-dropped](../plans/ideas-kept-and-dropped.md)).
- Refusing a change for its speed on GitHub's machines: the same code gave 3,000 to 24,000 ([decision-bounded-work](decision-bounded-work.md)).
